package mobile

import (
	"bytes"
	"testing"
)

func TestPrepareDoQQuerySetsMessageIDToZero(t *testing.T) {
	original := []byte{0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}
	query, id, err := prepareDoQQuery(original)
	if err != nil {
		t.Fatalf("prepareDoQQuery returned an error: %v", err)
	}
	if id != [2]byte{0x12, 0x34} {
		t.Fatalf("original ID was not preserved: %x", id)
	}
	if query[0] != 0 || query[1] != 0 {
		t.Fatalf("DoQ query ID must be zero, got %x", query[:2])
	}
	if !bytes.Equal(query[2:], original[2:]) {
		t.Fatal("query payload changed while preparing DoQ message")
	}
	if original[0] != 0x12 || original[1] != 0x34 {
		t.Fatal("prepareDoQQuery modified its input")
	}
}

func TestRestoreDoQResponseRestoresLocalMessageID(t *testing.T) {
	response := []byte{0, 0, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0}
	restored, err := restoreDoQResponse(response, [2]byte{0xab, 0xcd})
	if err != nil {
		t.Fatalf("restoreDoQResponse returned an error: %v", err)
	}
	if !bytes.Equal(restored[:2], []byte{0xab, 0xcd}) {
		t.Fatalf("local DNS ID was not restored: %x", restored[:2])
	}
}

func TestRestoreDoQResponseRejectsNonZeroMessageID(t *testing.T) {
	response := []byte{0, 1, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0}
	if _, err := restoreDoQResponse(response, [2]byte{0xab, 0xcd}); err == nil {
		t.Fatal("expected a non-zero DoQ response ID to be rejected")
	}
}
