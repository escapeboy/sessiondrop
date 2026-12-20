package deliver

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unicode/utf8"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/store"
)

func newEncoder(w io.Writer) *json.Encoder {
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	return enc
}

// words of the default message. English unless the machine's locale is Bulgarian (LC_ALL, else
// LC_MESSAGES, else LANG starts with "bg"). The Mac app sends its own default template, which
// `message` recognises, so the message follows the app's language instead.
type words struct {
	files, textHead, text, note, outside string
}

var (
	wordsEN = words{"Files from the owner:", "Text from the owner:", "Text:", "Note:", "; outside the working directory"}
	wordsBG = words{"Файлове от собственика:", "Текст от собственика:", "Текст:", "Бележка:", "; извън работната директория"}
)

// defaultTemplate is the app's default template text (MessageTemplate.defaultText in the Mac app).
func (w words) defaultTemplate() string {
	return sessiondropMark + " " + w.files + "\n{files}\n" + w.note + " {note}"
}

func envWords() words {
	for _, k := range []string{"LC_ALL", "LC_MESSAGES", "LANG"} {
		if v := os.Getenv(k); v != "" {
			if strings.HasPrefix(v, "bg") {
				return wordsBG
			}
			return wordsEN
		}
	}
	return wordsEN
}

// buildMessage renders the level-S text (spec §6 template):
//
//	[SessionDrop] Files from the owner:
//	- /home/dev/src/webshop/.sessiondrop/inbox/20261219-114502-screenshot.png (image/png, 412 KB)
//	Note: <note>
//
// A file outside the session's cwd is marked: reading it may ask for permission (ADR-0002).
func buildMessage(files []fileInfo, text, note, cwd string) string {
	return buildMessageIn(envWords(), files, text, note, cwd)
}

func buildMessageIn(w words, files []fileInfo, text, note, cwd string) string {
	var lines []string
	if len(files) > 0 {
		lines = append(lines, sessiondropMark+" "+w.files)
		lines = append(lines, fileLines(w, files, cwd)...)
	}
	if text != "" {
		if len(lines) == 0 {
			lines = append(lines, sessiondropMark+" "+w.textHead)
		} else {
			lines = append(lines, w.text)
		}
		lines = append(lines, text)
	}
	if note != "" {
		if len(lines) == 0 {
			lines = append(lines, sessiondropMark+" "+w.note+" "+note)
		} else {
			lines = append(lines, w.note+" "+note)
		}
	}
	return strings.Join(lines, "\n")
}

// fileLines is one "- path (mime, size)" line per file; a file outside the session's cwd is marked.
func fileLines(w words, files []fileInfo, cwd string) []string {
	var lines []string
	for _, f := range files {
		extra := ""
		if !inside(f.Path, cwd) {
			extra = w.outside
		}
		lines = append(lines, fmt.Sprintf("- %s (%s, %s%s)", f.Path, mimeOf(f.Path), humanSize(f.Size), extra))
	}
	return lines
}

const sessiondropMark = "[SessionDrop]"

// renderTemplate renders the owner's message template (app setting, `deliver --template`).
// Placeholders: {files} (the file lines, one per line, as in the default message), {text}, {note}.
// A template line whose placeholders are all empty is dropped, so an empty note leaves no
// "Note:" line; trailing blanks of a line are trimmed. The message always starts with
// "[SessionDrop]": the CLAUDE.md block recognises it by that mark, so it is prefixed when missing.
func renderTemplate(tpl string, files []fileInfo, text, note, cwd string) string {
	vals := map[string]string{
		"{files}": strings.Join(fileLines(envWords(), files, cwd), "\n"),
		"{text}":  text,
		"{note}":  note,
	}
	var out []string
	for _, line := range strings.Split(strings.ReplaceAll(tpl, "\r\n", "\n"), "\n") {
		used, nonEmpty := false, false
		for ph, v := range vals {
			if strings.Contains(line, ph) {
				used = true
				if v != "" {
					nonEmpty = true
				}
			}
		}
		if used && !nonEmpty {
			continue
		}
		// one pass, so a value that contains "{note}" is not expanded again
		line = strings.NewReplacer("{files}", vals["{files}"], "{text}", vals["{text}"], "{note}", vals["{note}"]).Replace(line)
		out = append(out, strings.TrimRight(line, " \t"))
	}
	msg := strings.TrimSpace(strings.Join(out, "\n"))
	if !strings.HasPrefix(msg, sessiondropMark) {
		msg = sessiondropMark + " " + msg
	}
	return msg
}

// sanitizeTemplate drops control characters other than newline and tab, and invisible format characters.
func sanitizeTemplate(t string) string {
	return stripInvisible(strings.Map(func(r rune) rune {
		if r == '\n' || r == '\t' {
			return r
		}
		if r == '\r' {
			return -1
		}
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) {
			return -1
		}
		return r
	}, t))
}

func inside(p, dir string) bool {
	if dir == "" {
		return false
	}
	rel, err := filepath.Rel(dir, p)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, "../")
}

var mimeByExt = map[string]string{
	".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif",
	".webp": "image/webp", ".svg": "image/svg+xml", ".heic": "image/heic", ".pdf": "application/pdf",
	".txt": "text/plain", ".md": "text/markdown", ".log": "text/plain", ".csv": "text/csv",
	".json": "application/json", ".html": "text/html", ".xml": "application/xml",
	".zip": "application/zip", ".gz": "application/gzip", ".tar": "application/x-tar",
	".mp4": "video/mp4", ".mov": "video/quicktime", ".mp3": "audio/mpeg", ".wav": "audio/wav",
}

// mimeOf maps the extension with a fixed table (independent of /etc/mime.types), else sniffs
// whether the head of the file is UTF-8 text.
func mimeOf(p string) string {
	if m, ok := mimeByExt[strings.ToLower(filepath.Ext(p))]; ok {
		return m
	}
	f, err := os.Open(p)
	if err != nil {
		return "application/octet-stream"
	}
	defer f.Close()
	buf := make([]byte, 512)
	n, _ := io.ReadFull(f, buf)
	head := buf[:n]
	if n == len(buf) { // a multi-byte rune may be cut at the 512-byte boundary
		for i := 0; i < 3 && !utf8.Valid(head); i++ {
			head = head[:len(head)-1]
		}
	}
	if utf8.Valid(head) && !strings.ContainsRune(string(head), 0) {
		return "text/plain"
	}
	return "application/octet-stream"
}

func humanSize(n int64) string {
	switch {
	case n < 1024:
		return fmt.Sprintf("%d B", n)
	case n < 1024*1024:
		return fmt.Sprintf("%d KB", (n+512)/1024)
	case n < 1024*1024*1024:
		return fmt.Sprintf("%.1f MB", float64(n)/(1024*1024))
	}
	return fmt.Sprintf("%.1f GB", float64(n)/(1024*1024*1024))
}

// writeLongText stores text over LongText characters as a .md file in the session's inbox
// (ADR-0002: <cwd>/.sessiondrop/inbox/, fallback ~/.sessiondrop/inbox/<key>/). This is a minimal writer
// local to deliver (store.recv implements the same rule): no symlink is followed in the
// directories it creates, the temp file is opened O_EXCL|O_NOFOLLOW, and the final name is a
// hard link (never overwrites). Files 0600, directories 0700.
func writeLongText(e *env, t *cc.Target, text string) (string, error) {
	name := e.now().Format("20060102-150405") + "-text.md"
	var lastErr error = errors.New("no inbox directory")
	if t.Session.CWD != "" {
		dir, err := realDirs(t.Session.CWD, ".sessiondrop", "inbox")
		if err == nil {
			err = store.CheckSessionDir(t.Session.CWD)
		}
		if err == nil {
			// another account must not have prepared the directories (item 9)
			for _, d := range []string{filepath.Dir(dir), dir} {
				if err = store.CheckInboxDir(d); err != nil {
					break
				}
			}
		}
		if err == nil {
			if p, err := writeNew(dir, name, []byte(text)); err == nil {
				return p, nil
			} else {
				lastErr = err
			}
		} else {
			lastErr = err
		}
	}
	if e.home != "" && t.Session.Key != "" && !strings.ContainsAny(t.Session.Key, `/\`) {
		dir, err := realDirs(e.home, ".sessiondrop", "inbox", t.Session.Key)
		if err != nil {
			return "", err
		}
		return writeNew(dir, name, []byte(text))
	}
	return "", lastErr
}

// realDirs walks base/elems..., creating missing directories with mode 0700. Every element
// must be a real directory (Lstat): a symlink or a file makes it fail. base itself is trusted.
func realDirs(base string, elems ...string) (string, error) {
	p := base
	for _, el := range elems {
		p = filepath.Join(p, el)
		fi, err := os.Lstat(p)
		if errors.Is(err, os.ErrNotExist) {
			if err := os.Mkdir(p, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
				return "", err
			}
			fi, err = os.Lstat(p)
		}
		if err != nil {
			return "", err
		}
		if !fi.IsDir() { // a symlink's Lstat mode is not a directory
			return "", fmt.Errorf("%s is not a directory", p)
		}
	}
	return p, nil
}

func writeNew(dir, name string, data []byte) (string, error) {
	part := filepath.Join(dir, "."+name+"."+randHex(4)+".part")
	f, err := os.OpenFile(part, os.O_CREATE|os.O_EXCL|os.O_WRONLY|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return "", err
	}
	defer os.Remove(part)
	if _, err := f.Write(data); err != nil {
		f.Close()
		return "", err
	}
	if err := f.Close(); err != nil {
		return "", err
	}
	base := strings.TrimSuffix(name, ".md")
	for i := 0; i < 1000; i++ {
		final := filepath.Join(dir, name)
		if i > 0 {
			final = filepath.Join(dir, fmt.Sprintf("%s-%d.md", base, i))
		}
		err := os.Link(part, final)
		if err == nil {
			return final, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return "", err
		}
	}
	return "", errors.New("too many files with the same name")
}
