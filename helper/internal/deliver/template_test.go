package deliver

import "testing"

func TestRenderTemplate(t *testing.T) {
	setLang(t, "bg_BG.UTF-8")
	cwd := "/home/dev/src/webshop"
	files := []fileInfo{
		{Path: "/home/dev/src/webshop/.sessiondrop/inbox/a.png", Size: 412 * 1024},
		{Path: "/home/k/.sessiondrop/inbox/s_1/b.txt", Size: 10},
	}
	fl := "- /home/dev/src/webshop/.sessiondrop/inbox/a.png (image/png, 412 KB)\n" +
		"- /home/k/.sessiondrop/inbox/s_1/b.txt (text/plain, 10 B; извън работната директория)"
	tpl := "[SessionDrop] Файлове от собственика:\n{files}\nБележка: {note}"
	if got, want := renderTemplate(tpl, files, "", "виж", cwd), "[SessionDrop] Файлове от собственика:\n"+fl+"\nБележка: виж"; got != want {
		t.Errorf("full:\ngot  %q\nwant %q", got, want)
	}
	// the default template gives the default message for files and a note, byte for byte
	if got, want := renderTemplate(tpl, files, "", "виж", cwd), buildMessage(files, "", "виж", cwd); got != want {
		t.Errorf("default template differs from buildMessage:\n%q\n%q", got, want)
	}
	// an empty note leaves no "Бележка:" line
	if got, want := renderTemplate(tpl, files, "", "", cwd), "[SessionDrop] Файлове от собственика:\n"+fl; got != want {
		t.Errorf("no note: %q", got)
	}
	// single-line template
	if got := renderTemplate("[SessionDrop] Ето: {files} {note}", files[:1], "", "n", cwd); got !=
		"[SessionDrop] Ето: - /home/dev/src/webshop/.sessiondrop/inbox/a.png (image/png, 412 KB) n" {
		t.Errorf("one line: %q", got)
	}
	if got := renderTemplate("[SessionDrop] Ето: {files} {note}", files[:1], "", "", cwd); got !=
		"[SessionDrop] Ето: - /home/dev/src/webshop/.sessiondrop/inbox/a.png (image/png, 412 KB)" {
		t.Errorf("one line, no note: %q", got)
	}
	// {text}; lines with only empty placeholders collapse
	if got := renderTemplate("[SessionDrop] Текст:\n{text}\n{files}\n{note}", nil, "здравей", "", cwd); got != "[SessionDrop] Текст:\nздравей" {
		t.Errorf("text: %q", got)
	}
	// the mark is added when the template does not start with it
	if got := renderTemplate("Ето: {note}", nil, "", "n", cwd); got != "[SessionDrop] Ето: n" {
		t.Errorf("prefix: %q", got)
	}
	// values are not expanded again
	if got := renderTemplate("[SessionDrop] {text} {note}", nil, "{note}", "x", cwd); got != "[SessionDrop] {note} x" {
		t.Errorf("re-expansion: %q", got)
	}
	if got := sanitizeTemplate("a\x1b[31mb\r\nc\td"); got != "a[31mb\nc\td" {
		t.Errorf("sanitizeTemplate: %q", got)
	}
	if message("", files, "", "x", cwd) != buildMessage(files, "", "x", cwd) {
		t.Error("no template must give the default message")
	}
}

func TestMessageLanguage(t *testing.T) {
	cwd := "/home/dev/src/webshop"
	files := []fileInfo{{Path: "/home/k/.sessiondrop/inbox/s_1/b.txt", Size: 10}}
	en := "[SessionDrop] Files from the owner:\n- /home/k/.sessiondrop/inbox/s_1/b.txt (text/plain, 10 B; outside the working directory)\nNote: look"
	bg := "[SessionDrop] Файлове от собственика:\n- /home/k/.sessiondrop/inbox/s_1/b.txt (text/plain, 10 B; извън работната директория)\nБележка: виж"

	// no template: the machine's locale decides, English by default
	setLang(t, "")
	if got := message("", files, "", "look", cwd); got != en {
		t.Errorf("default:\n%q", got)
	}
	setLang(t, "en_US.UTF-8")
	if got := message("", files, "", "look", cwd); got != en {
		t.Errorf("en_US:\n%q", got)
	}
	setLang(t, "bg_BG.UTF-8")
	if got := message("", files, "", "виж", cwd); got != bg {
		t.Errorf("bg_BG:\n%q", got)
	}
	if got := buildMessage(nil, "hi", "", cwd); got != "[SessionDrop] Текст от собственика:\nhi" {
		t.Errorf("bg text: %q", got)
	}
	t.Setenv("LC_ALL", "en_US.UTF-8") // LC_ALL wins over LANG
	if got := buildMessage(nil, "hi", "", cwd); got != "[SessionDrop] Text from the owner:\nhi" {
		t.Errorf("LC_ALL: %q", got)
	}

	// the app's default template gives the app's language whatever the machine's locale is
	setLang(t, "bg_BG.UTF-8")
	if got := message(wordsEN.defaultTemplate(), files, "", "look", cwd); got != en {
		t.Errorf("app en on a bg machine:\n%q", got)
	}
	setLang(t, "")
	if got := message(wordsBG.defaultTemplate(), files, "", "виж", cwd); got != bg {
		t.Errorf("app bg on an en machine:\n%q", got)
	}
	// and plain text still arrives with the default template
	if got := message(wordsEN.defaultTemplate(), nil, "hello", "", cwd); got != "[SessionDrop] Text from the owner:\nhello" {
		t.Errorf("default template, text only: %q", got)
	}
	// a changed template is rendered as written
	if got := message("[SessionDrop] Look: {note}", files, "", "x", cwd); got != "[SessionDrop] Look: x" {
		t.Errorf("custom: %q", got)
	}
}
