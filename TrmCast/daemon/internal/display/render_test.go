package display

import (
	"bytes"
	"image"
	"image/color"
	"image/jpeg"
	"os"
	"strings"
	"testing"
)

func cover(w, h int) image.Image {
	m := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			m.Set(x, y, color.RGBA{uint8(200 - 120*y/h), uint8(60 + 90*x/w), uint8(90 + 120*y/h), 255})
		}
	}
	return m
}

func TestRender(t *testing.T) {
	long := strings.Repeat("Veldig lang tittel med æøå ", 60)
	for name, c := range map[string]struct {
		t    Track
		w, h int
	}{
		"hub":     {Track{"Blå time på kjøkkenet", "Eksempelartisten", "Et album som ikke finnes", cover(640, 640)}, 1024, 600},
		"tv":      {Track{"Blå time på kjøkkenet", "Eksempelartisten", "Et album som ikke finnes", cover(640, 640)}, 1920, 1080},
		"nocover": {Track{"P2", "NRK", "", nil}, 1024, 600},
		"long":    {Track{long, long, long, cover(900, 400)}, 1024, 600},
		"oneword": {Track{strings.Repeat("Å", 500), "\x00\xff", "", cover(1, 1)}, 1024, 600},
		"empty":   {Track{}, 1024, 600},
	} {
		b, err := Render(c.t, c.w, c.h)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		m, err := jpeg.Decode(bytes.NewReader(b))
		if err != nil || m.Bounds().Dx() != c.w || m.Bounds().Dy() != c.h {
			t.Errorf("%s: %v %v", name, err, m)
		}
		if dir := os.Getenv("SAVE"); dir != "" {
			_ = os.WriteFile(dir+"/"+name+".jpg", b, 0o644)
		}
	}
}
