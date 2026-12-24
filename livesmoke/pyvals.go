package livesmoke

// 这一层把冒烟脚本里用到的 Python 语义补齐。场景函数的断言依赖 Python 的 repr、== 与
// 下标取值出错时的异常，取值、比较都走这里的函数：
// 出错时抛出 *pyExc（见下），由跑场景的那一层接住，记成本场景的一条失败原因。

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/big"
	"sort"
	"strconv"
	"strings"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/py"
)

// pyExc 是脚本里会被接住的异常：kind 是异常类名（KeyError / TypeError / SystemExit / HTTPError …），
// msg 是 str(exc) 的内容。
type pyExc struct {
	kind string
	msg  string
}

func (e *pyExc) Error() string { return e.kind + ": " + e.msg }

func throw(kind, msg string) {
	panic(&pyExc{kind: kind, msg: msg})
}

func throwf(kind, format string, a ...any) {
	panic(&pyExc{kind: kind, msg: fmt.Sprintf(format, a...)})
}

// guarded 跑 fn，把里面抛出的 *pyExc 收成 error 返回；别的 panic 原样往外抛（那是这段代码自己的错）。
func guarded(fn func()) (err error) {
	defer func() {
		if r := recover(); r != nil {
			if exc, ok := r.(*pyExc); ok {
				err = exc
				return
			}
			panic(r)
		}
	}()
	fn()
	return nil
}

// tuple 是 Python 的元组。断言里的期望值与实得值都按位置组成元组，repr 与 == 都照 Python 的规矩来：
// (a, b) 与 [a, b] 不相等。
type tuple []any

// 值的表示：JSON 解出来的是 *py.OD（保持键的插入顺序）、[]any、string、json.Number、bool、nil；
// 脚本自己算出来的数是 Go 的 int / float64。
func typeName(v any) string {
	switch x := v.(type) {
	case nil:
		return "NoneType"
	case bool:
		return "bool"
	case string:
		return "str"
	case []any:
		return "list"
	case tuple:
		return "tuple"
	case json.Number:
		if py.IsFloatLiteral(x.String()) {
			return "float"
		}
		return "int"
	case float64:
		return "float"
	case int, int64:
		return "int"
	case *py.OD:
		if x == nil {
			return "NoneType"
		}
		return "dict"
	}
	return fmt.Sprintf("%T", v)
}

// repr 是 Python 的 repr：字典按插入顺序，字符串只转义 " \ 与控制字符，其余原样输出。
func repr(v any) string {
	switch x := v.(type) {
	case nil:
		return "None"
	case bool:
		if x {
			return "True"
		}
		return "False"
	case string:
		return py.ReprStr(x)
	case []any:
		return "[" + joinRepr(x) + "]"
	case tuple:
		if len(x) == 1 {
			return "(" + repr(x[0]) + ",)"
		}
		return "(" + joinRepr(x) + ")"
	case *py.OD:
		if x == nil {
			return "None"
		}
		parts := make([]string, 0, len(x.Keys))
		for _, k := range x.Keys {
			parts = append(parts, py.ReprStr(k)+": "+repr(x.Vals[k]))
		}
		return "{" + strings.Join(parts, ", ") + "}"
	}
	return py.Str(v)
}

func joinRepr(xs []any) string {
	parts := make([]string, 0, len(xs))
	for _, x := range xs {
		parts = append(parts, repr(x))
	}
	return strings.Join(parts, ", ")
}

// pyStr 是 Python 的 str()：字符串原样，其余与 repr 相同。
func pyStr(v any) string {
	if s, ok := v.(string); ok {
		return s
	}
	return repr(v)
}

func truthy(v any) bool {
	switch x := v.(type) {
	case nil:
		return false
	case bool:
		return x
	case string:
		return x != ""
	case []any:
		return len(x) > 0
	case tuple:
		return len(x) > 0
	case json.Number:
		return py.ParseFloat(x.String()) != 0
	case float64:
		return x != 0
	case int:
		return x != 0
	case int64:
		return x != 0
	case *py.OD:
		return x != nil && len(x.Keys) > 0
	}
	return true
}

// orElse 是 Python 的 a or b。
func orElse(a, b any) any {
	if truthy(a) {
		return a
	}
	return b
}

// intValue 取出 Python 整数（int / bool / 不带小数点的 json.Number）；不是整数返回 nil。
func intValue(v any) *big.Int {
	switch x := v.(type) {
	case bool:
		if x {
			return big.NewInt(1)
		}
		return big.NewInt(0)
	case int:
		return big.NewInt(int64(x))
	case int64:
		return big.NewInt(x)
	case json.Number:
		if !py.IsFloatLiteral(x.String()) {
			if n, ok := py.ParseInt(x.String()); ok {
				return n
			}
		}
	}
	return nil
}

func floatValue(v any) (float64, bool) {
	if i := intValue(v); i != nil {
		f, _ := new(big.Float).SetInt(i).Float64()
		return f, true
	}
	switch x := v.(type) {
	case float64:
		return x, true
	case json.Number:
		return py.ParseFloat(x.String()), true
	}
	return 0, false
}

// pyEq 是 Python 的 ==：整数与浮点按值比（True == 1），列表与元组逐项比，字典按键值比，元组不等于列表。
func pyEq(a, b any) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	if ia, ib := intValue(a), intValue(b); ia != nil && ib != nil {
		return ia.Cmp(ib) == 0
	}
	switch x := a.(type) {
	case string:
		y, ok := b.(string)
		return ok && x == y
	case tuple:
		y, ok := b.(tuple)
		return ok && eqSeq(x, y)
	case []any:
		y, ok := b.([]any)
		return ok && eqSeq(x, y)
	case *py.OD:
		y, ok := b.(*py.OD)
		if !ok || len(x.Keys) != len(y.Keys) {
			return false
		}
		for _, k := range x.Keys {
			yv, found := y.Get(k)
			if !found || !pyEq(x.Vals[k], yv) {
				return false
			}
		}
		return true
	}
	fa, oka := floatValue(a)
	fb, okb := floatValue(b)
	return oka && okb && fa == fb
}

func eqSeq(a, b []any) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if !pyEq(a[i], b[i]) {
			return false
		}
	}
	return true
}

// item 是 Python 的 v[key]：字典缺键抛 KeyError，类型对不上抛 TypeError，下标越界抛 IndexError。
func item(v, key any) any {
	switch x := v.(type) {
	case *py.OD:
		if x == nil {
			break
		}
		k, ok := key.(string)
		if !ok {
			switch key.(type) {
			case []any, *py.OD:
				throwf("TypeError", "unhashable type: '%s'", typeName(key))
			}
			throwf("KeyError", "%s", repr(key))
		}
		if val, found := x.Get(k); found {
			return val
		}
		throwf("KeyError", "%s", repr(k))
	case []any:
		return seqItem(x, key, "list")
	case tuple:
		return seqItem(x, key, "tuple")
	case string:
		throw("TypeError", "string indices must be integers")
	}
	throwf("TypeError", "'%s' object is not subscriptable", typeName(v))
	return nil
}

func seqItem(seq []any, key any, name string) any {
	n := int64(len(seq))
	var i int64
	switch x := key.(type) {
	case int:
		i = int64(x)
	case int64:
		i = x
	case bool:
		if x {
			i = 1
		}
	case json.Number:
		if !py.IsFloatLiteral(x.String()) {
			if v, err := strconv.ParseInt(x.String(), 10, 64); err == nil {
				i = v
				break
			}
			throw("IndexError", "cannot fit 'int' into an index-sized integer")
		}
		throwf("TypeError", "%s indices must be integers or slices, not float", name)
	default:
		throwf("TypeError", "%s indices must be integers or slices, not %s", name, typeName(key))
	}
	if i < -n || i >= n {
		throwf("IndexError", "%s index out of range", name)
	}
	if i < 0 {
		i += n
	}
	return seq[i]
}

// get 是 Python 的 v.get(key)：只有字典有 get，别的类型抛 AttributeError。
func get(v any, key string) any {
	if d, ok := v.(*py.OD); ok && d != nil {
		if val, found := d.Get(key); found {
			return val
		}
		return nil
	}
	throwf("AttributeError", "'%s' object has no attribute 'get'", typeName(v))
	return nil
}

// setItem 是 Python 的 v[key] = val：只有字典支持，别的类型抛 TypeError。
func setItem(v any, key string, val any) {
	if d, ok := v.(*py.OD); ok && d != nil {
		d.Set(key, val)
		return
	}
	throwf("TypeError", "'%s' object does not support item assignment", typeName(v))
}

// listComp 是列表推导式 [fn(x) for x in xs]。
func listComp(xs any, fn func(any) any) []any {
	out := []any{}
	for _, x := range iterate(xs) {
		out = append(out, fn(x))
	}
	return out
}

// dictSet 按 Python 字典赋值的规矩写一键：键是字符串就原样用，别的可哈希值用它的 repr 当键，
// 这样插入顺序与 get 都和 Python 一致。
func dictSet(d *py.OD, key, val any) {
	if s, ok := key.(string); ok {
		d.Set(s, val)
		return
	}
	d.Set(repr(key), val)
}

func dictKey(key any) string {
	if s, ok := key.(string); ok {
		return s
	}
	return repr(key)
}

// dictValues 按插入顺序列出字典的值。
func dictValues(d *py.OD) []any {
	out := make([]any, 0, len(d.Keys))
	for _, k := range d.Keys {
		out = append(out, d.Vals[k])
	}
	return out
}

// iterate 是 for 循环遍历：列表逐项，字典遍历键，字符串逐字；不可遍历的类型抛 TypeError。
func iterate(v any) []any {
	switch x := v.(type) {
	case []any:
		return x
	case tuple:
		return x
	case *py.OD:
		if x != nil {
			out := make([]any, 0, len(x.Keys))
			for _, k := range x.Keys {
				out = append(out, k)
			}
			return out
		}
	case string:
		out := []any{}
		for _, r := range x {
			out = append(out, string(r))
		}
		return out
	}
	throwf("TypeError", "'%s' object is not iterable", typeName(v))
	return nil
}

// pyContains 是 Python 的 x in container。
func pyContains(container, x any) bool {
	switch c := container.(type) {
	case string:
		s, ok := x.(string)
		if !ok {
			throwf("TypeError", "'in <string>' requires string as left operand, not %s", typeName(x))
		}
		return strings.Contains(c, s)
	case []any:
		return seqContains(c, x)
	case tuple:
		return seqContains(c, x)
	case *py.OD:
		if c != nil {
			_, found := c.Get(dictKey(x))
			return found
		}
	}
	throwf("TypeError", "argument of type '%s' is not iterable", typeName(container))
	return false
}

func seqContains(seq []any, x any) bool {
	for _, e := range seq {
		if pyEq(e, x) {
			return true
		}
	}
	return false
}

// pySetEq 是 Python 里两个集合的 ==：不看顺序，元素按 == 比。pySet 收下来的「集合」是按首次出现的顺序排的列表，
// 两个这样的列表用 pyEq 比会变成逐项按位置比。
func pySetEq(a, b []any) bool {
	a, b = pySet(a), pySet(b)
	if len(a) != len(b) {
		return false
	}
	for _, x := range a {
		if !seqContains(b, x) {
			return false
		}
	}
	return true
}

// pyLen 是 Python 的 len()。
func pyLen(v any) int {
	switch x := v.(type) {
	case string:
		return py.Len(x)
	case []any:
		return len(x)
	case tuple:
		return len(x)
	case *py.OD:
		if x != nil {
			return len(x.Keys)
		}
	}
	throwf("TypeError", "object of type '%s' has no len()", typeName(v))
	return 0
}

// pyCompare 是 Python 的 a < b：字符串按码位比，数值按值比；其余组合抛 TypeError。
func pyCompare(a, b any) int {
	if x, ok := a.(string); ok {
		if y, ok := b.(string); ok {
			return strings.Compare(x, y)
		}
	}
	if ia, ib := intValue(a), intValue(b); ia != nil && ib != nil {
		return ia.Cmp(ib)
	}
	fa, oka := floatValue(a)
	fb, okb := floatValue(b)
	if oka && okb {
		switch {
		case fa < fb:
			return -1
		case fa > fb:
			return 1
		}
		return 0
	}
	throwf("TypeError", "'<' not supported between instances of '%s' and '%s'", typeName(a), typeName(b))
	return 0
}

// pySorted 是 sorted(xs)。
func pySorted(xs []any) []any {
	out := append([]any{}, xs...)
	sort.SliceStable(out, func(i, j int) bool { return pyCompare(out[i], out[j]) < 0 })
	return out
}

// pySet 把可遍历的值收成集合：按首次出现的顺序留一份，之后的比较与交集都按 == 来。
func pySet(values []any) []any {
	out := []any{}
	for _, v := range values {
		if !seqContains(out, v) {
			out = append(out, v)
		}
	}
	return out
}

// mustDumps 用 py 包的 JSON 编码器编码。它只在这批值上出 NaN 一类的错，出错时按 Python 的 ValueError 抛出。
func mustDumps(v any, o py.EncOpts) []byte {
	text, err := py.DumpsSeps(v, o)
	if err != nil {
		if internal, ok := err.(*py.InternalError); ok {
			panic(&pyExc{kind: internal.Kind, msg: internal.Msg})
		}
		panic(err)
	}
	return []byte(text)
}

// round1 是 Python 的 round(x, 1)：结果仍是浮点，所以 3 记作 3.0。
func round1(x float64) float64 {
	f, err := strconv.ParseFloat(strconv.FormatFloat(x, 'f', 1, 64), 64)
	if err != nil {
		return x
	}
	return f
}

// dumpsIndent 是 json.dumps(v, ensure_ascii=False, indent=n)：数组与对象的每一项各占一行，
// 空的数组与对象写成 [] 与 {}。
func dumpsIndent(v any, indent int) (string, error) {
	var b strings.Builder
	if err := encodeIndented(&b, v, indent, 0); err != nil {
		return "", err
	}
	return b.String(), nil
}

func encodeIndented(b *strings.Builder, v any, indent, level int) error {
	pad := strings.Repeat(" ", indent*(level+1))
	switch x := v.(type) {
	case *py.OD:
		if len(x.Keys) == 0 {
			b.WriteString("{}")
			return nil
		}
		b.WriteString("{\n")
		for i, k := range x.Keys {
			if i > 0 {
				b.WriteString(",\n")
			}
			b.WriteString(pad)
			var key bytes.Buffer
			py.Quote(&key, k)
			b.WriteString(key.String())
			b.WriteString(": ")
			if err := encodeIndented(b, x.Vals[k], indent, level+1); err != nil {
				return err
			}
		}
		b.WriteString("\n" + strings.Repeat(" ", indent*level) + "}")
	case []any:
		if len(x) == 0 {
			b.WriteString("[]")
			return nil
		}
		b.WriteString("[\n")
		for i, e := range x {
			if i > 0 {
				b.WriteString(",\n")
			}
			b.WriteString(pad)
			if err := encodeIndented(b, e, indent, level+1); err != nil {
				return err
			}
		}
		b.WriteString("\n" + strings.Repeat(" ", indent*level) + "]")
	case tuple:
		return encodeIndented(b, []any(x), indent, level)
	default:
		s, err := py.Dumps(v)
		if err != nil {
			return err
		}
		b.WriteString(s)
	}
	return nil
}
