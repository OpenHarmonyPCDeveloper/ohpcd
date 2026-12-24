package livesmoke

import "testing"

// 两个集合相等不看顺序。接入层回写评论的先后与建 run 的先后不一定相同：
// 「评论按提交做标记」那一项拿评论里的标记与 run 的头提交号比，两边是同样的两个提交、顺序相反时也应当相等。
func TestPySetEqIgnoresOrder(t *testing.T) {
	older, newer := "b2c3", "c3d4"
	if pyEq(pySet([]any{newer, older}), pySet([]any{older, newer})) {
		t.Fatal("前提不成立：按位置比较时，这两种顺序应当不相等")
	}
	if !pySetEq([]any{newer, older, newer}, []any{older, newer}) {
		t.Fatal("同样的两个集合，只是顺序不同、一边有重复，应当相等")
	}
	if pySetEq([]any{older}, []any{older, newer}) {
		t.Fatal("一边多一个元素，不应当相等")
	}
	if pySetEq([]any{}, []any{""}) {
		t.Fatal("空集合与只有一个空串的集合不应当相等")
	}
}
