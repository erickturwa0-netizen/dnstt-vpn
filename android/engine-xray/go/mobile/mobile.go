package mobile
import libxray "github.com/xtls/libxray"
func Invoke(requestJSON string) string { return libxray.Invoke(requestJSON) }
