package slimproto

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"sync"
	"syscall"
	"time"
)

const (
	DeviceIDSqueezePlay byte = 12

	helloReconnect uint16 = 0x4000
	// reconnectLimit is shorter than GONE_LIMIT in Silence.pm in the plugin.
	reconnectLimit = 25 * time.Second

	// Lyrion sends something every 5 seconds. When it has been hanging for longer than hangLimit, it
	// carries out everything that was pressed in the meantime as soon as it wakes up.
	hangLimit  = 30 * time.Second
	wakeSettle = 10 * time.Second
)

// DialContext opens the connection to Lyrion. Tests with an artificial clock replace it.
var DialContext = (&net.Dialer{Timeout: 5 * time.Second, KeepAlive: 15 * time.Second}).DialContext

type StrmCommand struct {
	Command          byte // 's','p','u','q','f','t','a'
	Autostart        byte
	Format           byte // 'f','m','a','o','p'
	PCMSampleSize    byte
	PCMSampleRate    byte
	PCMChannels      byte
	PCMEndianness    byte
	Threshold        byte
	SPDIFEnable      byte
	TransitionPeriod byte
	TransitionType   byte
	Flags            byte
	OutputThreshold  byte
	Slaves           byte
	ReplayGain       uint32
	ServerPort       uint16
	ServerIP         net.IP
	RequestString    string
}

type AudgCommand struct {
	OldGainL uint32
	OldGainR uint32
	Adjust   byte
	Preamp   byte
	GainL    uint32 // 16.16 fixed point (65536 = 100%)
	GainR    uint32
}

type StatData struct {
	Event           string // 4-byte code: STMc, STMs, STMt, STMp, STMr, STMd, STMu, STMf, STMn
	StreamBufSize   uint32
	StreamBufFull   uint32
	BytesReceived   uint64
	OutputBufSize   uint32
	OutputBufFull   uint32
	ElapsedSec      uint32
	ElapsedMs       uint32
	ServerTimestamp uint32
	ErrorCode       uint16
}

type Handler interface {
	OnConnected()
	OnDisconnected(err error)
	OnStrm(cmd StrmCommand)
	OnAudg(cmd AudgCommand)
	OnAude(spdif, dac bool)
	OnSetName(name string)
	GetPlayerName() string
}

type Client struct {
	serverHost    string
	serverPort    int
	mac           [6]byte
	uuid          [16]byte
	audioMode     string
	maxSampleRate int
	handler       Handler

	startTime time.Time
	lastFrame time.Time // when Lyrion was last heard; only used by the goroutine in Run
	refused   bool      // Lyrion was not running at the last attempt; only used by the goroutine in Run
	wokeAt    time.Time // when Lyrion was last heard again after hanging, protected by connMu
	writeMu   sync.Mutex
	connMu    sync.Mutex
	conn      net.Conn
	connected bool
}

func NewClient(serverHost string, serverPort int, mac [6]byte, uuid [16]byte, audioMode string, maxSampleRate int, handler Handler) *Client {
	if maxSampleRate <= 0 {
		maxSampleRate = 96000
	}
	return &Client{
		serverHost:    serverHost,
		serverPort:    serverPort,
		mac:           mac,
		uuid:          uuid,
		audioMode:     audioMode,
		maxSampleRate: maxSampleRate,
		handler:       handler,
		startTime:     time.Now(),
	}
}

func (c *Client) IsConnected() bool {
	c.connMu.Lock()
	defer c.connMu.Unlock()
	return c.connected
}

// JustWoke reports whether Lyrion has been hanging until a moment ago, so that a command from it may be
// minutes old.
func (c *Client) JustWoke() bool {
	c.connMu.Lock()
	defer c.connMu.Unlock()
	return !c.wokeAt.IsZero() && time.Since(c.wokeAt) < wakeSettle
}

// heard notes that Lyrion has sent something. A Lyrion that has been started again has forgotten
// everything that was pressed, so then nothing it sends is old.
func (c *Client) heard() {
	if gone := time.Since(c.lastFrame); !c.lastFrame.IsZero() && gone > hangLimit && !c.refused {
		log.Printf("[%s] Lyrion did not answer for %.0f s. Nothing starts from a command that may be old", c.name(), gone.Seconds())
		c.connMu.Lock()
		c.wokeAt = time.Now()
		c.connMu.Unlock()
	}
	c.refused = false
	c.lastFrame = time.Now()
}

func (c *Client) name() string {
	if c.handler == nil {
		return net.HardwareAddr(c.mac[:]).String()
	}
	return c.handler.GetPlayerName()
}

// isRefused reports whether err means that nothing listens at the other end. 10061 is the code on Windows.
func isRefused(err error) bool {
	return errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.Errno(10061))
}

func (c *Client) jiffies() uint32 {
	return uint32(time.Since(c.startTime).Milliseconds())
}

// Run maintains a persistent SlimProto TCP session with exponential reconnect backoff.
func (c *Client) Run(ctx context.Context) {
	backoff := time.Second
	for {
		select {
		case <-ctx.Done():
			c.Close()
			return
		default:
		}

		err := c.connectAndServe(ctx)
		if c.handler != nil {
			c.handler.OnDisconnected(err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
			if backoff < 10*time.Second {
				backoff *= 2
				if backoff > 10*time.Second {
					backoff = 10 * time.Second
				}
			}
		}
	}
}

func (c *Client) Close() {
	c.connMu.Lock()
	conn := c.conn
	c.conn = nil
	c.connected = false
	c.connMu.Unlock()
	if conn != nil {
		_ = c.writePacket(conn, "BYE!", []byte{0})
		_ = conn.Close()
	}
}

func (c *Client) connectAndServe(ctx context.Context) error {
	addr := net.JoinHostPort(c.serverHost, fmt.Sprintf("%d", c.serverPort))
	conn, err := DialContext(ctx, "tcp", addr)
	if err != nil {
		c.refused = c.refused || isRefused(err)
		return err
	}

	c.connMu.Lock()
	c.conn = conn
	c.connected = true
	c.connMu.Unlock()

	defer func() {
		c.connMu.Lock()
		if c.conn == conn {
			c.conn = nil
			c.connected = false
		}
		c.connMu.Unlock()
		_ = conn.Close()
	}()

	go func() {
		<-ctx.Done()
		_ = conn.Close()
	}()

	if err := c.sendHELO(conn); err != nil {
		return err
	}
	if c.handler != nil {
		c.handler.OnConnected()
	}

	var lenBuf [2]byte
	for {
		_ = conn.SetReadDeadline(time.Now().Add(45 * time.Second))
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return err
		}
		frameLen := int(binary.BigEndian.Uint16(lenBuf[:]))
		if frameLen < 4 {
			return fmt.Errorf("slimproto: short frame len %d", frameLen)
		}
		frame := make([]byte, frameLen)
		if _, err := io.ReadFull(conn, frame); err != nil {
			return err
		}
		c.heard()
		op := string(frame[0:4])
		payload := frame[4:]
		c.dispatch(op, payload)
	}
}

func (c *Client) dispatch(op string, payload []byte) {
	switch op {
	case "strm":
		if len(payload) < 24 {
			return
		}
		cmd := StrmCommand{
			Command:          payload[0],
			Autostart:        payload[1],
			Format:           payload[2],
			PCMSampleSize:    payload[3],
			PCMSampleRate:    payload[4],
			PCMChannels:      payload[5],
			PCMEndianness:    payload[6],
			Threshold:        payload[7],
			SPDIFEnable:      payload[8],
			TransitionPeriod: payload[9],
			TransitionType:   payload[10],
			Flags:            payload[11],
			OutputThreshold:  payload[12],
			Slaves:           payload[13],
			ReplayGain:       binary.BigEndian.Uint32(payload[14:18]),
			ServerPort:       binary.BigEndian.Uint16(payload[18:20]),
			ServerIP:         net.IPv4(payload[20], payload[21], payload[22], payload[23]),
			RequestString:    string(payload[24:]),
		}
		if c.handler != nil {
			c.handler.OnStrm(cmd)
		}
	case "audg":
		if len(payload) < 18 {
			return
		}
		cmd := AudgCommand{
			OldGainL: binary.BigEndian.Uint32(payload[0:4]),
			OldGainR: binary.BigEndian.Uint32(payload[4:8]),
			Adjust:   payload[8],
			Preamp:   payload[9],
			GainL:    binary.BigEndian.Uint32(payload[10:14]),
			GainR:    binary.BigEndian.Uint32(payload[14:18]),
		}
		if c.handler != nil {
			c.handler.OnAudg(cmd)
		}
	case "aude":
		if len(payload) >= 2 && c.handler != nil {
			c.handler.OnAude(payload[0] != 0, payload[1] != 0)
		}
	case "setd":
		if len(payload) >= 1 && payload[0] == 0 {
			if len(payload) == 1 && c.handler != nil {
				_ = c.SendSETD(0, c.handler.GetPlayerName())
			} else if len(payload) > 1 && c.handler != nil {
				c.handler.OnSetName(string(payload[1:]))
			}
		}
	}
}

func (c *Client) sendHELO(conn net.Conn) error {
	sr := c.maxSampleRate
	codecs := "flc,mp3,aac,ogg,ops,wav,pcm"
	switch c.audioMode {
	case "mp3":
		sr = 48000
		codecs = "mp3"
	case "flac48":
		sr = 48000
	}
	caps := fmt.Sprintf("CanHTTPS=1,Model=squeezelite,ModelName=TrmCast,AccuratePlayPoints=0,HasDigitalOut=1,MaxSampleRate=%d,%s", sr, codecs)
	payload := make([]byte, 36+len(caps))
	payload[0] = DeviceIDSqueezePlay
	payload[1] = 0
	copy(payload[2:8], c.mac[:])
	copy(payload[8:24], c.uuid[:])
	// Tell Lyrion that this is the same process after a short break, so that it neither restarts the
	// music nor loses a pause. After a longer break the plugin has stopped the room, and Lyrion has to
	// send that stop again.
	if !c.lastFrame.IsZero() && time.Since(c.lastFrame) < reconnectLimit {
		binary.BigEndian.PutUint16(payload[24:26], helloReconnect)
	}
	// bytes_received_H, bytes_received_L = 0
	copy(payload[34:36], "EN")
	copy(payload[36:], caps)
	return c.writePacket(conn, "HELO", payload)
}

func (c *Client) SendSTAT(st StatData) error {
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil {
		return nil
	}
	payload := make([]byte, 53)
	copy(payload[0:4], st.Event)
	// [4] num_crlf, [5] mas_init, [6] mas_mode
	binary.BigEndian.PutUint32(payload[7:11], st.StreamBufSize)
	binary.BigEndian.PutUint32(payload[11:15], st.StreamBufFull)
	binary.BigEndian.PutUint32(payload[15:19], uint32(st.BytesReceived>>32))
	binary.BigEndian.PutUint32(payload[19:23], uint32(st.BytesReceived&0xFFFFFFFF))
	binary.BigEndian.PutUint16(payload[23:25], 0xFFFF) // wired/full signal
	binary.BigEndian.PutUint32(payload[25:29], c.jiffies())
	binary.BigEndian.PutUint32(payload[29:33], st.OutputBufSize)
	binary.BigEndian.PutUint32(payload[33:37], st.OutputBufFull)
	binary.BigEndian.PutUint32(payload[37:41], st.ElapsedSec)
	binary.BigEndian.PutUint16(payload[41:43], 0)
	binary.BigEndian.PutUint32(payload[43:47], st.ElapsedMs)
	binary.BigEndian.PutUint32(payload[47:51], st.ServerTimestamp)
	binary.BigEndian.PutUint16(payload[51:53], st.ErrorCode)
	return c.writePacket(conn, "STAT", payload)
}

func (c *Client) SendRESP(rawHeaders []byte) error {
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil {
		return nil
	}
	return c.writePacket(conn, "RESP", rawHeaders)
}

// SendMETA passes on the metadata of a radio station, so that Lyrion shows the song.
func (c *Client) SendMETA(block []byte) error {
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil {
		return nil
	}
	return c.writePacket(conn, "META", block)
}

func (c *Client) SendDSCO(reason byte) error {
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil {
		return nil
	}
	return c.writePacket(conn, "DSCO", []byte{reason})
}

func (c *Client) SendSETD(id byte, value string) error {
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil {
		return nil
	}
	payload := make([]byte, 1+len(value))
	payload[0] = id
	copy(payload[1:], value)
	return c.writePacket(conn, "SETD", payload)
}

func (c *Client) writePacket(conn net.Conn, op string, payload []byte) error {
	buf := make([]byte, 8+len(payload))
	copy(buf[0:4], op)
	binary.BigEndian.PutUint32(buf[4:8], uint32(len(payload)))
	copy(buf[8:], payload)
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, err := conn.Write(buf)
	return err
}
