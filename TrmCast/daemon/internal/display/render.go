// Package display draws the "now playing" picture for a screen that shows what a room plays.
package display

import (
	"bytes"
	_ "embed"
	"image"
	"image/color"
	"image/jpeg"
	"math"
	"strings"
	"sync"
	"unicode"

	_ "image/gif"
	_ "image/png"

	"golang.org/x/image/draw"
	"golang.org/x/image/font"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/math/fixed"
	_ "golang.org/x/image/webp"
)

//go:embed fonts/Inter-Regular.ttf
var regularTTF []byte

//go:embed fonts/Inter-SemiBold.ttf
var semiBoldTTF []byte

var fonts = sync.OnceValues(func() (r, b *opentype.Font) {
	r, _ = opentype.Parse(regularTTF)
	b, _ = opentype.Parse(semiBoldTTF)
	return
})

// Track is what the picture shows.
type Track struct {
	Title, Artist, Album string
	Cover                image.Image // may be nil
}

var (
	white = color.RGBA{255, 255, 255, 255}
	soft  = color.RGBA{215, 215, 218, 255}
	dim   = color.RGBA{160, 160, 166, 255}
)

// Render draws the track as a w x h JPEG: the cover to the left, the text to the right, on a dark,
// blurred copy of the cover.
func Render(t Track, w, h int) ([]byte, error) {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	draw.Draw(img, img.Bounds(), image.NewUniform(color.RGBA{14, 14, 16, 255}), image.Point{}, draw.Src)

	margin := h / 9
	left := margin
	if t.Cover != nil && !t.Cover.Bounds().Empty() {
		backdrop(img, t.Cover)
		side := h - 2*margin
		if limit := w * 47 / 100; side > limit {
			side = limit
		}
		box := image.Rect(margin, (h-side)/2, margin+side, (h-side)/2+side)
		drawCover(img, t.Cover, box, side/28)
		left = box.Max.X + margin*3/4
	}
	drawText(img, t, left, w-margin*3/4, h)

	var out bytes.Buffer
	err := jpeg.Encode(&out, img, &jpeg.Options{Quality: 92})
	return out.Bytes(), err
}

// backdrop blurs the cover by shrinking it to a few pixels and enlarging it again.
func backdrop(dst *image.RGBA, cover image.Image) {
	b := cover.Bounds()
	cut := b
	if h := b.Dx() * dst.Bounds().Dy() / dst.Bounds().Dx(); h > 0 && h < b.Dy() {
		cut = image.Rect(b.Min.X, b.Min.Y+(b.Dy()-h)/2, b.Max.X, b.Min.Y+(b.Dy()+h)/2)
	}
	small := image.NewRGBA(image.Rect(0, 0, 8, 5))
	draw.BiLinear.Scale(small, small.Bounds(), cover, cut, draw.Src, nil)
	draw.CatmullRom.Scale(dst, dst.Bounds(), small, small.Bounds(), draw.Src, nil)
	draw.Draw(dst, dst.Bounds(), image.NewUniform(color.RGBA{0, 0, 0, 165}), image.Point{}, draw.Over)
}

func drawCover(dst *image.RGBA, cover image.Image, box image.Rectangle, radius int) {
	b := cover.Bounds()
	size := box.Dx()
	cw, ch := size, size
	if b.Dx() > b.Dy() {
		ch = size * b.Dy() / b.Dx()
	} else {
		cw = size * b.Dx() / b.Dy()
	}
	pic := image.NewRGBA(image.Rect(0, 0, cw, ch))
	draw.CatmullRom.Scale(pic, pic.Bounds(), cover, b, draw.Src, nil)
	at := image.Rect(0, 0, cw, ch).Add(image.Pt(box.Min.X+(size-cw)/2, box.Min.Y+(size-ch)/2))
	draw.DrawMask(dst, at, pic, image.Point{}, rounded{pic.Bounds(), float64(radius)}, image.Point{}, draw.Over)
}

// rounded is a mask with round corners and smooth edges.
type rounded struct {
	r      image.Rectangle
	radius float64
}

func (m rounded) ColorModel() color.Model { return color.AlphaModel }
func (m rounded) Bounds() image.Rectangle { return m.r }
func (m rounded) At(x, y int) color.Color {
	px, py := float64(x)+.5, float64(y)+.5
	dx := math.Max(m.radius-px, px-(float64(m.r.Dx())-m.radius))
	dy := math.Max(m.radius-py, py-(float64(m.r.Dy())-m.radius))
	if dx <= 0 || dy <= 0 {
		return color.Alpha{255}
	}
	return color.Alpha{uint8(255 * math.Min(1, math.Max(0, m.radius-math.Hypot(dx, dy)+.5)))}
}

type line struct {
	text  string
	face  font.Face
	size  int
	color color.Color
	gap   int // space above
}

func drawText(img *image.RGBA, t Track, left, right, h int) {
	regular, bold := fonts()
	if regular == nil || bold == nil || right <= left {
		return
	}
	width := fixed.I(right - left)
	var lines []line
	add := func(text string, f *opentype.Font, size, max, gap int, c color.Color) {
		text = clean(text)
		if text == "" {
			return
		}
		face, err := opentype.NewFace(f, &opentype.FaceOptions{Size: float64(size), DPI: 72, Hinting: font.HintingNone})
		if err != nil {
			return
		}
		for i, s := range wrap(face, text, width, max) {
			g := size / 6
			if i == 0 {
				g = gap
			}
			lines = append(lines, line{s, face, size, c, g})
		}
	}
	add(t.Title, bold, h*9/100, 3, 0, white)
	add(t.Artist, regular, h*58/1000, 2, h*45/1000, soft)
	if !strings.EqualFold(clean(t.Album), clean(t.Title)) {
		add(t.Album, regular, h*42/1000, 2, h*30/1000, dim)
	}
	if len(lines) == 0 {
		return
	}
	lines[0].gap = 0
	total := 0
	for _, l := range lines {
		total += l.gap + l.size
	}
	y := (h - total) / 2
	for _, l := range lines {
		y += l.gap
		d := font.Drawer{Dst: img, Src: image.NewUniform(l.color), Face: l.face, Dot: fixed.P(left, y+l.size*88/100)}
		d.DrawString(l.text)
		y += l.size
	}
}

// clean removes control characters and joins runs of white space.
func clean(s string) string {
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(s, ""))
	if r := []rune(s); len(r) > 400 {
		s = string(r[:400])
	}
	return strings.Join(strings.Fields(s), " ")
}

// wrap breaks text into at most max lines and ends a cut text with an ellipsis.
func wrap(face font.Face, text string, width fixed.Int26_6, max int) []string {
	fits := func(s string) bool { return font.MeasureString(face, s) <= width }
	shorten := func(s string) string {
		r := []rune(s)
		for len(r) > 0 && !fits(strings.TrimRight(string(r), " ,.-")+"…") {
			r = r[:len(r)-1]
		}
		return strings.TrimRight(string(r), " ,.-") + "…"
	}
	var out []string
	words := strings.Fields(text)
	for len(words) > 0 {
		if len(out) == max-1 {
			if rest := strings.Join(words, " "); fits(rest) {
				return append(out, rest)
			} else {
				return append(out, shorten(rest))
			}
		}
		n := 1
		for n < len(words) && fits(strings.Join(words[:n+1], " ")) {
			n++
		}
		if s := strings.Join(words[:n], " "); fits(s) {
			out = append(out, s)
		} else {
			return append(out, shorten(strings.Join(words, " "))) // one word wider than the screen
		}
		words = words[n:]
	}
	return out
}
