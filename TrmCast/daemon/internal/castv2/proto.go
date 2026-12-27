package castv2

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
)

const (
	MaxFrameSize = 256 * 1024

	ProtocolVersionCastV2_1_0 uint64 = 0
	PayloadTypeString         uint64 = 0
	PayloadTypeBinary         uint64 = 1

	NamespaceConnection = "urn:x-cast:com.google.cast.tp.connection"
	NamespaceHeartbeat  = "urn:x-cast:com.google.cast.tp.heartbeat"
	NamespaceReceiver   = "urn:x-cast:com.google.cast.receiver"
	NamespaceMedia      = "urn:x-cast:com.google.cast.media"
	NamespaceMultizone  = "urn:x-cast:com.google.cast.multizone"

	DefaultMediaReceiverAppID = "CC1AD845"
	DefaultSenderID           = "sender-0"
	DefaultReceiverID         = "receiver-0"
)

// CastMessage mirrors extensions.api.cast_channel.CastMessage.
type CastMessage struct {
	ProtocolVersion uint64
	SourceID        string
	DestinationID   string
	Namespace       string
	PayloadType     uint64
	PayloadUTF8     string
	PayloadBinary   []byte
}

func appendVarint(dst []byte, v uint64) []byte {
	var buf [binary.MaxVarintLen64]byte
	n := binary.PutUvarint(buf[:], v)
	return append(dst, buf[:n]...)
}

func appendTag(dst []byte, fieldNum uint64, wireType uint64) []byte {
	return appendVarint(dst, (fieldNum<<3)|wireType)
}

func appendBytes(dst []byte, fieldNum uint64, b []byte) []byte {
	dst = appendTag(dst, fieldNum, 2)
	dst = appendVarint(dst, uint64(len(b)))
	return append(dst, b...)
}

func appendString(dst []byte, fieldNum uint64, s string) []byte {
	dst = appendTag(dst, fieldNum, 2)
	dst = appendVarint(dst, uint64(len(s)))
	return append(dst, s...)
}

// Marshal encodes a CastMessage into protobuf wire bytes (without the 4-byte TCP length prefix).
func (m *CastMessage) Marshal() []byte {
	est := 32 + len(m.SourceID) + len(m.DestinationID) + len(m.Namespace) + len(m.PayloadUTF8) + len(m.PayloadBinary)
	out := make([]byte, 0, est)
	// Field 1: protocol_version (required enum/varint, 0 = CASTV2_1_0)
	out = appendTag(out, 1, 0)
	out = appendVarint(out, m.ProtocolVersion)
	// Field 2: source_id
	out = appendString(out, 2, m.SourceID)
	// Field 3: destination_id
	out = appendString(out, 3, m.DestinationID)
	// Field 4: namespace
	out = appendString(out, 4, m.Namespace)
	// Field 5: payload_type (required enum/varint, 0 = STRING, 1 = BINARY)
	out = appendTag(out, 5, 0)
	out = appendVarint(out, m.PayloadType)
	// Field 6 or 7: payload
	if m.PayloadType == PayloadTypeBinary {
		out = appendBytes(out, 7, m.PayloadBinary)
	} else {
		out = appendString(out, 6, m.PayloadUTF8)
	}
	return out
}

// UnmarshalCastMessage decodes protobuf wire bytes into a CastMessage.
func UnmarshalCastMessage(raw []byte) (*CastMessage, error) {
	msg := &CastMessage{}
	i := 0
	for i < len(raw) {
		tag, n := binary.Uvarint(raw[i:])
		if n <= 0 {
			return nil, errors.New("castv2: invalid protobuf tag varint")
		}
		i += n
		fieldNum := tag >> 3
		wireType := tag & 0x07

		switch wireType {
		case 0: // varint
			v, vn := binary.Uvarint(raw[i:])
			if vn <= 0 {
				return nil, errors.New("castv2: invalid protobuf varint value")
			}
			i += vn
			switch fieldNum {
			case 1:
				msg.ProtocolVersion = v
			case 5:
				msg.PayloadType = v
			}
		case 2: // length-delimited
			l, ln := binary.Uvarint(raw[i:])
			if ln <= 0 {
				return nil, errors.New("castv2: invalid protobuf length varint")
			}
			i += ln
			if l > uint64(len(raw)-i) {
				return nil, errors.New("castv2: truncated length-delimited field")
			}
			val := raw[i : i+int(l)]
			i += int(l)
			switch fieldNum {
			case 2:
				msg.SourceID = string(val)
			case 3:
				msg.DestinationID = string(val)
			case 4:
				msg.Namespace = string(val)
			case 6:
				msg.PayloadUTF8 = string(val)
			case 7:
				cp := make([]byte, len(val))
				copy(cp, val)
				msg.PayloadBinary = cp
			}
		case 1: // 64-bit fixed (skip unknown)
			if len(raw)-i < 8 {
				return nil, errors.New("castv2: truncated 64-bit field")
			}
			i += 8
		case 5: // 32-bit fixed (skip unknown)
			if len(raw)-i < 4 {
				return nil, errors.New("castv2: truncated 32-bit field")
			}
			i += 4
		default:
			return nil, fmt.Errorf("castv2: unsupported wire type %d", wireType)
		}
	}
	return msg, nil
}

// WriteFrame writes a 4-byte big-endian length-prefixed CastMessage.
func WriteFrame(w io.Writer, m *CastMessage) error {
	payload := m.Marshal()
	if len(payload) > MaxFrameSize {
		return fmt.Errorf("castv2: frame too large (%d)", len(payload))
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

// ReadFrame reads a 4-byte big-endian length-prefixed CastMessage.
func ReadFrame(r io.Reader) (*CastMessage, error) {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return nil, err
	}
	size := binary.BigEndian.Uint32(hdr[:])
	if size == 0 || size > MaxFrameSize {
		return nil, fmt.Errorf("castv2: invalid frame size %d", size)
	}
	buf := make([]byte, size)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, err
	}
	return UnmarshalCastMessage(buf)
}
