package stream

import (
	"fmt"
	"io"
	"net/http"
	"testing"
)

func TestPictureKeepsThePreviousOne(t *testing.T) {
	p, err := NewProxy("127.0.0.1", 0)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	get := func(path string) (int, string) {
		resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d%s", p.Port(), path))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b)
	}
	one, two := p.SetPicture("a", []byte("one")), p.SetPicture("a", []byte("two"))
	other := p.SetPicture("b", []byte("other"))
	for path, want := range map[string]string{one: "one", two: "two", other: "other"} {
		if code, body := get(path); code != 200 || body != want {
			t.Errorf("%s: %d %q, want %q", path, code, body, want)
		}
	}
	p.SetPicture("a", []byte("three"))
	if code, _ := get(one); code != 404 {
		t.Errorf("the oldest picture is still there: %d", code)
	}
	if code, _ := get("/picture/unknown.jpg"); code != 404 {
		t.Errorf("unknown picture: %d", code)
	}
}
