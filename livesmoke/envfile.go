package livesmoke

// env 文件的读取：原冒烟脚本 load_env 的移植。`smoke control --env-file` 也用它把文件里的键读进进程环境。

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strings"
	"unicode/utf8"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// readTextFile 对应 Path(path).read_text(encoding="utf-8")：严格按 UTF-8 解码，\r\n 与 \r 都当 \n。
// 读不了、解不了时返回 *pyExc。
func readTextFile(path string) (string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", osError(err, path)
	}
	text, err := decodeUTF8(raw)
	if err != nil {
		return "", err
	}
	text = strings.ReplaceAll(text, "\r\n", "\n")
	return strings.ReplaceAll(text, "\r", "\n"), nil
}

// LoadEnvFile 逐行读 KEY=VALUE：首尾空白去掉，值两端的引号去掉，空行、# 开头的行、没有 = 的行跳过。
// 返回的 *py.OD 保持文件里的先后顺序。读不了、不是 UTF-8 时返回 *pyExc（FileNotFoundError 等）。
func LoadEnvFile(path string) (*py.OD, error) {
	text, err := readTextFile(path)
	if err != nil {
		return nil, err
	}
	out := py.NewOD()
	for _, line := range py.SplitLines(text) {
		line = py.Strip(line)
		if line == "" || strings.HasPrefix(line, "#") || !strings.Contains(line, "=") {
			continue
		}
		key, value, _ := strings.Cut(line, "=")
		out.Set(py.Strip(key), strings.Trim(py.Strip(value), "\"'"))
	}
	return out, nil
}

// ApplyEnvFile 把 env 文件里的键按文件里的先后顺序写进进程环境；进程环境里已经有同名变量（哪怕是空串）的不动。
// 同名键在文件里出现多次时只有第一次算数（LoadEnvFile 读出来就是每键一项）。
func ApplyEnvFile(env *py.OD, lookup func(string) (string, bool), setenv func(string, string) error) error {
	for _, key := range env.Keys {
		if _, have := lookup(key); have {
			continue
		}
		if err := setenv(key, pyStr(env.Vals[key])); err != nil {
			return err
		}
	}
	return nil
}

// osError 把读文件的错写成 Python 那边的异常（文案相同），调用方按类名决定怎么退出。
func osError(err error, name string) error {
	quoted := py.ReprStr(name)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return &pyExc{kind: "FileNotFoundError", msg: "[Errno 2] No such file or directory: " + quoted}
	case errors.Is(err, fs.ErrPermission):
		return &pyExc{kind: "PermissionError", msg: "[Errno 13] Permission denied: " + quoted}
	}
	if info, statErr := os.Stat(name); statErr == nil && info.IsDir() {
		return &pyExc{kind: "IsADirectoryError", msg: "[Errno 21] Is a directory: " + quoted}
	}
	return &pyExc{kind: "OSError", msg: err.Error()}
}

// decodeUTF8 按 UTF-8 严格解码（对应 open(..., encoding="utf-8")）；解不了时报出字节位置与原因。
func decodeUTF8(b []byte) (string, error) {
	if utf8.Valid(b) {
		return string(b), nil
	}
	for i := 0; i < len(b); {
		c := b[i]
		if c < 0x80 {
			i++
			continue
		}
		width := 0
		switch {
		case c&0xE0 == 0xC0:
			width = 2
		case c&0xF0 == 0xE0:
			width = 3
		case c&0xF8 == 0xF0:
			width = 4
		}
		if width == 0 {
			return "", utf8Error(b, i, "invalid start byte")
		}
		if i+width > len(b) {
			return "", utf8Error(b, i, "unexpected end of data")
		}
		for j := 1; j < width; j++ {
			if b[i+j]&0xC0 != 0x80 {
				return "", utf8Error(b, i+j, "invalid continuation byte")
			}
		}
		i += width
	}
	return string(b), nil
}

func utf8Error(b []byte, pos int, reason string) error {
	return &pyExc{
		kind: "UnicodeDecodeError",
		msg:  fmt.Sprintf("'utf-8' codec can't decode byte 0x%02x in position %d: %s", b[pos], pos, reason),
	}
}
