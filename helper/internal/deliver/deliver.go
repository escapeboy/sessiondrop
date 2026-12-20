// Package deliver puts paths and text into a Claude Code session (spec §6, ADR-0001):
// level T (tmux bracketed paste), S (inbox socket message) or C (nothing; the client keeps
// the path in the clipboard).
package deliver

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/store"
)

// GuardPrefix limits delivery to test sessions. While it is non-empty, deliver refuses
// (exit 4, reason "guard") every session whose Claude Code name or tmux session name does not
// start with it. Release builds clear it with
// -ldflags "-X github.com/escapeboy/sessiondrop/helper/internal/deliver.GuardPrefix=".
var GuardPrefix = "sessiondrop-e2e-"

// LongText is the length (in characters) above which text is written to a .md file.
const LongText = 4000

const (
	LevelT = "T"
	LevelS = "S"
	LevelC = "C"
)

// env is everything deliver touches outside itself; tests replace it.
type env struct {
	lookup  func(key string) (*cc.Target, error)
	refresh func(t *cc.Target) (state, waitingFor string, ok bool)
	tmux    func(stdin []byte, args ...string) error
	dial    func(path string) (net.Conn, error)
	now     func() time.Time
	sleep   func(time.Duration)
	home    string
	stdout  io.Writer
	stdin   io.Reader
	log     func(action, path string) // actions and paths only, never contents
}

func systemEnv() *env {
	home, _ := os.UserHomeDir()
	return &env{
		log:     store.Log,
		lookup:  cc.Lookup,
		refresh: func(t *cc.Target) (string, string, bool) { return t.Refresh() },
		tmux: func(stdin []byte, args ...string) error {
			c := exec.Command("tmux", args...)
			if stdin != nil {
				c.Stdin = strings.NewReader(string(stdin))
			}
			out, err := c.CombinedOutput()
			if err != nil {
				return fmt.Errorf("tmux %s: %v: %s", args[0], err, strings.TrimSpace(string(out)))
			}
			return nil
		},
		dial:   func(p string) (net.Conn, error) { return net.DialTimeout("unix", p, 5*time.Second) },
		now:    time.Now,
		sleep:  time.Sleep,
		home:   home,
		stdout: os.Stdout,
		stdin:  os.Stdin,
	}
}

var sys = systemEnv()

type request struct {
	Key, Mode, Action string
	Paths             []string
	Text, Note        string
	Template          string
}

// result is proto.DeliverResult plus what the client needs besides it.
type result struct {
	proto.DeliverResult
	Error *errorObj `json:"error,omitempty"`
}

type errorObj struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(v string) error { *m = append(*m, v); return nil }

// CmdDeliver implements
// `sessiondrop deliver --session <key> --mode auto|tmux|socket|none [--action paste|send] [--path <p>]… [--text <t>] [--note <t>] [--template <t>]`.
// `--input-json` reads {"text","note","template"} (all optional) from stdin instead of the three
// flags, which are visible in ps.
func CmdDeliver(args []string) int { return run(sys, args) }

// message is the level-S text: the default layout, or the owner's template (level S only; a
// paste into the input line carries the paths or the text unchanged).
func message(tpl string, files []fileInfo, text, note, cwd string) string {
	if tpl == "" {
		return buildMessage(files, text, note, cwd)
	}
	// the app's default template: the default message (it also carries plain text) in the app's language
	for _, w := range []words{wordsEN, wordsBG} {
		if tpl == w.defaultTemplate() {
			return buildMessageIn(w, files, text, note, cwd)
		}
	}
	return renderTemplate(tpl, files, text, note, cwd)
}

func run(e *env, args []string) int {
	fs := flag.NewFlagSet("deliver", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	var r request
	var paths multi
	fs.StringVar(&r.Key, "session", "", "")
	fs.StringVar(&r.Mode, "mode", "auto", "")
	fs.StringVar(&r.Action, "action", "paste", "")
	fs.Var(&paths, "path", "")
	fs.StringVar(&r.Text, "text", "", "")
	fs.StringVar(&r.Note, "note", "", "")
	fs.StringVar(&r.Template, "template", "", "")
	inputJSON := fs.Bool("input-json", false, "")
	if err := fs.Parse(args); err != nil {
		return fail(e, proto.ExitUsage, "deliver: %v", err)
	}
	r.Paths = paths
	if *inputJSON {
		// text, note and template come from stdin, not argv (argv is visible in ps)
		if r.Text != "" || r.Note != "" || r.Template != "" {
			return fail(e, proto.ExitUsage, "deliver: --input-json cannot be combined with --text, --note or --template")
		}
		in, err := readInputJSON(e.stdin)
		if err != nil {
			return fail(e, proto.ExitUsage, "deliver: --input-json: %v", err)
		}
		r.Text, r.Note, r.Template = in.Text, in.Note, in.Template
	}
	switch {
	case fs.NArg() > 0:
		return fail(e, proto.ExitUsage, "deliver: unexpected arguments %q", fs.Args())
	case r.Key == "":
		return fail(e, proto.ExitUsage, "deliver: --session is required")
	case !slices.Contains([]string{"auto", "tmux", "socket", "none"}, r.Mode):
		return fail(e, proto.ExitUsage, "deliver: --mode must be auto, tmux, socket or none")
	case r.Action != "paste" && r.Action != "send":
		return fail(e, proto.ExitUsage, "deliver: --action must be paste or send")
	case len(r.Paths) == 0 && r.Text == "" && r.Note == "":
		return fail(e, proto.ExitUsage, "deliver: nothing to deliver (--path, --text or --note)")
	}
	for _, p := range r.Paths {
		if hasControl(p) {
			return fail(e, proto.ExitUsage, "deliver: path %q contains a control character", p)
		}
	}
	r.Text, r.Note = sanitize(r.Text), sanitize(r.Note)
	r.Template = sanitizeTemplate(r.Template)
	return deliver(e, r)
}

// maxInputJSON bounds the --input-json object (long text becomes a file, so this is generous).
const maxInputJSON = 16 << 20

// inputJSON is the object of --input-json; every field is optional and means what the flag of the
// same name means.
type inputJSON struct {
	Text     string `json:"text"`
	Note     string `json:"note"`
	Template string `json:"template"`
}

// readInputJSON reads exactly one JSON object from r.
func readInputJSON(r io.Reader) (inputJSON, error) {
	var in inputJSON
	if r == nil {
		return in, errors.New("no stdin")
	}
	dec := json.NewDecoder(io.LimitReader(r, maxInputJSON))
	if err := dec.Decode(&in); err != nil {
		return in, fmt.Errorf("expected one JSON object on stdin: %v", err)
	}
	if _, err := dec.Token(); err != io.EOF {
		return in, errors.New("expected one JSON object on stdin, found more data after it")
	}
	return in, nil
}

// sanitize makes text safe to paste into a terminal: CR and CRLF become LF, and ESC, every
// other C0 control, DEL and C1 controls are removed (keeping LF and TAB). Without this,
// "\x1b[201~" would end the bracketed paste early and a following "\r" would submit the
// line (spec principle 4). Invalid UTF-8 bytes (a raw 8-bit C1 such as 0x9b) are already
// turned into U+FFFD. Invisible and format characters are removed too (see stripInvisible).
func sanitize(s string) string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	return stripInvisible(strings.Map(func(r rune) rune {
		if r == '\n' || r == '\t' {
			return r
		}
		if isControl(r) {
			return -1
		}
		return r
	}, s))
}

func isControl(r rune) bool { return r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) }

// isFormat is every Unicode format character (category Cf: zero-width U+200B-200F and
// U+2060-2064, bidi controls U+202A-202E and U+2066-2069, U+FEFF, soft hyphen, tag characters
// U+E0000-E007F and the rest of Cf) plus the supplementary variation selectors U+E0100-E01EF,
// which hide data the same way. The ordinary variation selectors U+FE00-FE0F stay: emoji need them.
func isFormat(r rune) bool {
	switch r {
	case 0x034F, 0x115F, 0x1160, 0x2800, 0x3164, 0xFFA0: // blank-looking letters and marks outside Cf
		return true
	}
	return unicode.Is(unicode.Cf, r) || (r >= 0xE0100 && r <= 0xE01EF)
}

// stripInvisible removes format characters that make text look different from what it is
// (hidden instructions, reordered text). The one exception is the zero width joiner U+200D
// between two emoji or symbols: it builds family, profession and flag emoji sequences, and
// between symbols it carries nothing readable. Everywhere else (and so U+200C too) it is removed.
func stripInvisible(s string) string {
	if !strings.ContainsFunc(s, isFormat) {
		return s
	}
	rs := []rune(s)
	out := make([]rune, 0, len(rs))
	for i, r := range rs {
		if r == 0x200D && i > 0 && i+1 < len(rs) && joinsSymbols(rs[i-1], rs[i+1]) {
			out = append(out, r)
			continue
		}
		if !isFormat(r) {
			out = append(out, r)
		}
	}
	return string(out)
}

func joinsSymbols(prev, next rune) bool {
	sym := func(r rune) bool { return unicode.Is(unicode.So, r) || unicode.Is(unicode.Sk, r) }
	return (sym(prev) || prev == 0xFE0F) && sym(next)
}

func hasControl(s string) bool {
	if !utf8.ValidString(s) {
		return true
	}
	for _, r := range s {
		if isControl(r) || isFormat(r) {
			return true
		}
	}
	return false
}

func deliver(e *env, r request) int {
	t, err := e.lookup(r.Key)
	if errors.Is(err, cc.ErrNoSession) {
		return fail(e, proto.ExitNoSession, "deliver: no session %s", r.Key)
	}
	if errors.Is(err, cc.ErrAmbiguousSession) {
		return fail(e, proto.ExitNoSession, "deliver: %v", err)
	}
	if err != nil {
		return fail(e, proto.ExitIO, "deliver: %v", err)
	}
	if !guardAllows(t) {
		return refuse(e, result{}, "guard", "deliver: session %q is not a test session (guard %q)", t.Session.Name, GuardPrefix)
	}
	files, err := statPaths(r.Paths)
	if err != nil {
		return fail(e, proto.ExitIO, "deliver: %v", err)
	}
	var res result
	text := r.Text
	if utf8.RuneCountInString(text) > LongText {
		p, err := writeLongText(e, t, text)
		if err != nil {
			return fail(e, proto.ExitIO, "deliver: long text: %v", err)
		}
		res.Written = append(res.Written, p)
		fi, err := statPaths([]string{p})
		if err != nil {
			return fail(e, proto.ExitIO, "deliver: %v", err)
		}
		files = append(files, fi...)
		text = ""
	}

	var reasons []string
	for _, lvl := range ladder(r.Mode, r.Action) {
		if lvl == LevelC {
			res.Level = LevelC
			if r.Mode == "none" {
				reasons = append(reasons, "mode-none")
			}
			break
		}
		if why := unavailable(t, lvl); why != "" {
			reasons = append(reasons, why)
			continue
		}
		var err error
		switch lvl {
		case LevelT:
			err = pasteTmux(e, t.Session.Tmux.Pane, pasteSegments(pathsOf(files), joinNonEmpty(" ", text, r.Note)))
		case LevelS:
			predicted := predictHeld(t)
			if err = sendSocket(e, t.SocketPath, message(r.Template, files, text, r.Note, t.Session.CWD)); err == nil {
				res.Held = observeHeld(e, t, predicted)
			}
		}
		if err != nil {
			reasons = append(reasons, fmt.Sprintf("%s-error: %v", strings.ToLower(lvl), err))
			continue
		}
		res.Level = lvl
		break
	}
	res.Reason = strings.Join(reasons, "; ")
	if res.Level == "" {
		res.Level = LevelC
		return refuse(e, res, res.Reason, "deliver: level %s unavailable: %s", strings.ToUpper(r.Mode), res.Reason)
	}
	e.logDelivery("deliver-"+res.Level+" "+r.Key, r.Paths, res.Written)
	_ = proto.Print(e.stdout, res)
	return proto.ExitOK
}

func (e *env) logDelivery(action string, paths, written []string) {
	if e.log == nil {
		return
	}
	if len(paths)+len(written) == 0 {
		e.log(action, "")
	}
	for _, p := range append(slices.Clone(paths), written...) {
		e.log(action, p)
	}
}

// ladder is the order levels are tried (ADR-0001 "Избор на ниво"). An explicit mode tries
// only that level; failing it is exit 4.
func ladder(mode, action string) []string {
	switch mode {
	case "tmux":
		return []string{LevelT}
	case "socket":
		return []string{LevelS}
	case "none":
		return []string{LevelC}
	}
	if action == "send" {
		return []string{LevelS, LevelT, LevelC}
	}
	return []string{LevelT, LevelS, LevelC}
}

// unavailable returns why a level cannot be used for t, or "".
func unavailable(t *cc.Target, lvl string) string {
	s := t.Session
	switch lvl {
	case LevelT:
		switch {
		case s.Tmux == nil:
			return "no-tmux-pane"
		case s.State == "waiting":
			return "session-waiting" // pasted text is lost while a prompt or menu is open
		case s.State == "unknown":
			return "session-state-unknown"
		case !slices.Contains(s.Deliver, "tmux"):
			return "tmux-disabled"
		case GuardPrefix != "" && !strings.HasPrefix(s.Tmux.Session, GuardPrefix):
			return "guard-tmux" // the pane belongs to a tmux session outside the guard
		}
	case LevelS:
		switch {
		case t.SocketPath == "":
			return "no-socket"
		case !slices.Contains(s.Deliver, "socket"):
			return "socket-disabled"
		}
	}
	return ""
}

func guardAllows(t *cc.Target) bool {
	if GuardPrefix == "" {
		return true
	}
	if t.CCName != "" && strings.HasPrefix(t.CCName, GuardPrefix) {
		return true
	}
	return t.Session.Tmux != nil && strings.HasPrefix(t.Session.Tmux.Session, GuardPrefix)
}

// --- level T --------------------------------------------------------------------------------

var imageExt = map[string]bool{".png": true, ".jpg": true, ".jpeg": true, ".gif": true, ".webp": true}

func isImage(p string) bool { return imageExt[strings.ToLower(filepath.Ext(p))] }

// pasteSegments splits what is pasted into separate pastes: each image path alone (pasted
// together with other paths, the separator is lost and the order swaps: findings §0.3), the
// other paths together with a space before and after, then the text.
func pasteSegments(paths []string, text string) []string {
	var segs, group []string
	flush := func() {
		if len(group) > 0 {
			segs = append(segs, " "+strings.Join(group, " ")+" ")
			group = nil
		}
	}
	for _, p := range paths {
		if isImage(p) {
			flush()
			segs = append(segs, p)
		} else {
			group = append(group, p)
		}
	}
	flush()
	if text != "" {
		if len(segs) > 0 && !strings.HasSuffix(segs[len(segs)-1], " ") {
			text = " " + text
		}
		segs = append(segs, text)
	}
	return segs
}

// pasteTmux pastes each segment with load-buffer + paste-buffer -p (bracketed, no Enter).
// It never uses send-keys.
func pasteTmux(e *env, pane string, segs []string) error {
	for i, s := range segs {
		if i > 0 {
			e.sleep(150 * time.Millisecond)
		}
		buf := "sessiondrop-" + randHex(6)
		if err := e.tmux([]byte(s), "load-buffer", "-b", buf, "-"); err != nil {
			return err
		}
		if err := e.tmux(nil, "paste-buffer", "-p", "-d", "-b", buf, "-t", pane); err != nil {
			_ = e.tmux(nil, "delete-buffer", "-b", buf)
			return err
		}
	}
	return nil
}

// --- level S --------------------------------------------------------------------------------

type wireMessage struct {
	Type    string      `json:"type"`
	Message wireContent `json:"message"`
	Prio    string      `json:"priority"`
}

type wireContent struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

// encodeMessage is the one line written to the socket: no auth line, no
// <cross-session-message> envelope, no from-mode (ADR-0001).
func encodeMessage(content string) []byte {
	var b strings.Builder
	enc := newEncoder(&b)
	_ = enc.Encode(wireMessage{Type: "user", Message: wireContent{Role: "user", Content: content}, Prio: "next"})
	return []byte(b.String())
}

func sendSocket(e *env, path string, content string) error {
	c, err := e.dial(path)
	if err != nil {
		return err
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(30 * time.Second))
	if _, err := c.Write(encodeMessage(content)); err != nil {
		return err
	}
	if uc, ok := c.(*net.UnixConn); ok {
		_ = uc.CloseWrite()
	}
	return nil
}

// predictHeld is the class-based forecast (ADR-0001): a bypass session without
// crossSessionInbound "accept" holds a message that does not assert a permission mode.
func predictHeld(t *cc.Target) string {
	switch {
	case t.Accept:
		return "no"
	case t.Bypass == "yes":
		return "expected"
	case t.Bypass == "no":
		return "no"
	}
	return "unknown"
}

// observeHeld watches an idle interactive session for 2 s after sending: a held message opens
// a permission prompt; a started turn means it was delivered. Busy and headless sessions show
// no signal, so the forecast stands.
func observeHeld(e *env, t *cc.Target, predicted string) string {
	if predicted == "no" || t.Session.State != "idle" || t.Session.Mode != "interactive" {
		return predicted
	}
	deadline := e.now().Add(2 * time.Second)
	for e.now().Before(deadline) {
		e.sleep(200 * time.Millisecond)
		state, waitingFor, ok := e.refresh(t)
		if !ok {
			return predicted
		}
		switch {
		case state == "waiting" && waitingFor == "permission prompt":
			return "yes"
		case state == "busy":
			return "no"
		}
	}
	return predicted
}

// --- helpers --------------------------------------------------------------------------------

type fileInfo struct {
	Path string
	Size int64
}

func pathsOf(fs []fileInfo) []string {
	out := make([]string, len(fs))
	for i, f := range fs {
		out[i] = f.Path
	}
	return out
}

func statPaths(paths []string) ([]fileInfo, error) {
	var out []fileInfo
	for _, p := range paths {
		abs, err := filepath.Abs(p)
		if err != nil {
			return nil, err
		}
		fi, err := os.Stat(abs)
		if err != nil {
			return nil, err
		}
		if fi.IsDir() {
			return nil, fmt.Errorf("%s is a directory (folders are not supported)", abs)
		}
		out = append(out, fileInfo{Path: abs, Size: fi.Size()})
	}
	return out, nil
}

func joinNonEmpty(sep string, parts ...string) string {
	var out []string
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return strings.Join(out, sep)
}

func randHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func fail(e *env, code int, format string, a ...any) int {
	_ = proto.Print(e.stdout, map[string]any{"error": errorObj{Code: code, Message: fmt.Sprintf(format, a...)}})
	return code
}

// refuse is exit 4 with the result shape, so the client sees level C and the reason.
func refuse(e *env, res result, reason, format string, a ...any) int {
	res.Level = LevelC
	res.Reason = reason
	e.logDelivery("deliver-refused "+reason, nil, nil)
	res.Error = &errorObj{Code: proto.ExitUndeliverable, Message: fmt.Sprintf(format, a...)}
	_ = proto.Print(e.stdout, res)
	return proto.ExitUndeliverable
}
