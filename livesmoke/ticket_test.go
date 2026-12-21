package livesmoke

// control issue-ticket 的单元测试：票据那一行的写法、票据文件的写法（只新建、0600、内容原样），以及签票据
// 之前与之中的几道关口——校验不过的错在碰数据库之前就抛出，工位组找不到时原样往外传；签得成的那条路走到
// 真的服务层（工位组服务、凭证服务），核对交给它的组、主机名、备注与写库的先后。事务是假的：这里不连库，
// SQL 本身由这两个服务自己的测试与连库测试覆盖。

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	goruntime "runtime"
	"slices"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/credential"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/domain"
)

const ticketTestTenant = "11111111-1111-4111-8111-111111111111"

// write：事务上发出去的一条语句与它的参数。
type write struct {
	sql  string
	args []any
}

// spyTx：签票据路径上的假事务。QueryRow 依次给出 rows 里的假行，用完了就是 Scan 报 scanErr 的一行
// （pgx.ErrNoRows = 没有这个组）；Exec 把语句与参数记进 writes。calls 按先后记下每一次调用——
// 校验没过、组没找到的时候都不该走到写库。
type spyTx struct {
	pgx.Tx
	rows    []pgx.Row
	scanErr error
	queries []write
	writes  []write
	calls   []string
}

func (tx *spyTx) QueryRow(ctx context.Context, sql string, args ...any) pgx.Row {
	tx.calls = append(tx.calls, "QueryRow")
	tx.queries = append(tx.queries, write{sql: sql, args: args})
	if len(tx.rows) == 0 {
		return stubRow{err: tx.scanErr}
	}
	row := tx.rows[0]
	tx.rows = tx.rows[1:]
	return row
}

func (tx *spyTx) Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error) {
	tx.calls = append(tx.calls, "Exec")
	tx.writes = append(tx.writes, write{sql: sql, args: args})
	return pgconn.NewCommandTag("INSERT 0 1"), nil
}

// stubRow：Scan 只会给出固定结果的假行。
type stubRow struct{ err error }

func (r stubRow) Scan(dest ...any) error { return r.err }

// okRow：查到了一行、只有一列（核对租户、核对组用的那种）。
type okRow struct{}

func (okRow) Scan(dest ...any) error { return nil }

// chainHeadRow：审计链的链头（锁链时读的 kind、序号、哈希）——一条还没有事件的系统链。
type chainHeadRow struct{}

func (chainHeadRow) Scan(dest ...any) error {
	*dest[0].(*string) = "system"
	return nil
}

// groupRow：按名字查工位组查到的那一行（worker_groups 读的十三列，顺序相同）。只填后面用得到的那几列。
type groupRow struct{ id string }

func (r groupRow) Scan(dest ...any) error {
	if len(dest) != 13 {
		return fmt.Errorf("按名字查工位组读 %d 列，假行按 13 列写", len(dest))
	}
	id, err := control.ParseUUID(r.id)
	if err != nil {
		return err
	}
	tenant, err := control.ParseUUID(ticketTestTenant)
	if err != nil {
		return err
	}
	*dest[0].(*control.UUID) = id
	*dest[1].(*control.UUID) = tenant
	*dest[2].(*string) = "build"
	*dest[3].(*string) = ""
	*dest[4].(*string) = "private"
	*dest[5].(*bool) = false
	*dest[6].(*string) = "someone"
	*dest[8].(*string) = "someone"
	return nil
}

// argTexts：语句的参数逐个转成文本——UUID 与 pgtype.Text 按它们装着的值写，别的按 %v。
func argTexts(args []any) []string {
	out := make([]string, len(args))
	for i, a := range args {
		switch v := a.(type) {
		case control.UUID:
			out[i] = v.String()
		case pgtype.Text:
			out[i] = "<NULL>"
			if v.Valid {
				out[i] = v.String
			}
		default:
			out[i] = fmt.Sprint(a)
		}
	}
	return out
}

func TestTicketLine(t *testing.T) {
	host := "worker-a"
	cases := map[string]struct {
		ticket IssuedTicket
		out    string
		want   string
	}{
		"默认组，不限主机名": {
			ticket: IssuedTicket{TicketID: "t-1", Secret: "s3cr3t", MaxUses: 3, TTLMinutes: 30},
			out:    "/var/lib/ohpcd-runner/join.ticket",
			want:   "票据已写入 <OUT>（max_uses=3，ttl=30 分钟，登记后进租户的默认组，主机名不限，ticket_id=t-1）",
		},
		"指定组与主机名": {
			ticket: IssuedTicket{TicketID: "t-2", Secret: "s3cr3t-too", GroupName: "build", MaxUses: 1, TTLMinutes: 60, Hostname: &host},
			out:    "/var/lib/ohpcd-runner/./join.ticket",
			want:   "票据已写入 <OUT>（max_uses=1，ttl=60 分钟，登记后进工位组 build，只限主机名 worker-a，ticket_id=t-2）",
		},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			got := c.ticket.Line(c.out)
			want := strings.ReplaceAll(c.want, "<OUT>", filepath.Clean(c.out))
			if got != want {
				t.Errorf("输出那一行不对\n得到：%s\n想要：%s", got, want)
			}
			if c.ticket.Secret != "" && strings.Contains(got, c.ticket.Secret) {
				t.Error("票据明文出现在输出里")
			}
		})
	}
}

func TestWriteTicketFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "runner", "sub", "join.ticket")
	if TicketFileExists(path) {
		t.Error("还没有的文件不该算已经存在")
	}
	if err := WriteTicketFile(path, "ticket-secret-123"); err != nil {
		t.Fatalf("写票据文件：%v", err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("读回票据文件：%v", err)
	}
	if string(raw) != "ticket-secret-123" {
		t.Errorf("文件内容 %q，要的是票据明文本身（不带换行）", raw)
	}
	if goruntime.GOOS != "windows" {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Errorf("文件权限 %o，要的是 600", perm)
		}
	}
	if !TicketFileExists(path) {
		t.Error("写好的文件该算已经存在")
	}
	// 已经有的文件不覆盖：第二张票据写不进去，第一张原样留着
	err = WriteTicketFile(path, "another-secret")
	if !errors.Is(err, ErrTicketFileExists) {
		t.Errorf("已有的文件：得到 %v，要的是 ErrTicketFileExists", err)
	}
	if raw, _ = os.ReadFile(path); string(raw) != "ticket-secret-123" {
		t.Errorf("已有的票据被改写了：%q", raw)
	}
}

func TestTicketFileExistsOnDirectory(t *testing.T) {
	dir := t.TempDir()
	if !TicketFileExists(dir) {
		t.Error("--out 指到一个已有的目录时该算已经存在（那里写不进票据）")
	}
}

func TestResolveOwnerWithoutName(t *testing.T) {
	owner, err := ResolveOwner("")
	if err != nil || owner != nil {
		t.Errorf("没给 --owner：得到 (%v, %v)，要的是 (nil, nil)", owner, err)
	}
}

// 校验不过的错都在碰数据库之前抛出：是 422，事务上一条语句都没发出去。
func TestIssueTicketValidatesBeforeDatabase(t *testing.T) {
	badHost := " worker-a "
	cases := map[string]struct {
		tenant string
		opts   TicketOptions
		want   string
	}{
		"租户不是 UUID": {
			tenant: "not-a-uuid",
			opts:   TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 60, Note: "note"},
			want:   "tenant_id 必须是 UUID",
		},
		"max_uses 不是正数": {
			tenant: ticketTestTenant,
			opts:   TicketOptions{Out: "x", MaxUses: 0, TTLMinutes: 60, Note: "note"},
			want:   "max_uses 必须是 >= 1 的整数",
		},
		"有效期不是正数": {
			tenant: ticketTestTenant,
			opts:   TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 0, Note: "note"},
			want:   "ttl 必须是正的 timedelta",
		},
		"备注是空串": {
			tenant: ticketTestTenant,
			opts:   TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 60},
			want:   "created_by 必须是非空字符串",
		},
		"主机名带首尾空白": {
			tenant: ticketTestTenant,
			opts:   TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 60, Note: "note", Hostname: &badHost},
			want:   "hostname 必须是非空字符串（不含首尾空白）",
		},
		"给了工位组时租户也要先过校验": {
			tenant: "not-a-uuid",
			opts:   TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 60, Note: "note", Group: "build"},
			want:   "tenant_id 必须是 UUID",
		},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			tx := &spyTx{}
			_, err := issueTicketTx(context.Background(), tx, &credential.Service{}, c.tenant, c.opts)
			domainErr, ok := domain.AsError(err)
			if !ok {
				t.Fatalf("得到 %v（%T），要的是 *domain.Error", err, err)
			}
			if domainErr.Status != 422 {
				t.Errorf("状态码 %d，要的是 422", domainErr.Status)
			}
			if !strings.HasPrefix(domainErr.Message, c.want) {
				t.Errorf("错误正文 %q，要以 %q 开头", domainErr.Message, c.want)
			}
			if len(tx.calls) != 0 {
				t.Errorf("校验没过却碰了数据库：%v", tx.calls)
			}
		})
	}
}

// 工位组找不到：查了那一条语句就停，错误原样往外传（404），不签票据。
func TestIssueTicketGroupNotFound(t *testing.T) {
	tx := &spyTx{scanErr: pgx.ErrNoRows}
	_, err := issueTicketTx(context.Background(), tx, &credential.Service{}, ticketTestTenant,
		TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 60, Note: "note", Group: "no-such-group"})
	domainErr, ok := domain.AsError(err)
	if !ok || domainErr.Status != 404 {
		t.Fatalf("得到 %v（%T），要的是 404 的 *domain.Error", err, err)
	}
	if domainErr.Message != "worker group not found: no-such-group" {
		t.Errorf("错误正文 %q", domainErr.Message)
	}
	if strings.Join(tx.calls, ",") != "QueryRow" {
		t.Errorf("事务上的语句 %v，要的是只查一次工位组", tx.calls)
	}
}

// 查工位组时数据库出错：错误原样往外传（不是业务上的错），不签票据。
func TestIssueTicketGroupLookupFailure(t *testing.T) {
	boom := errors.New("数据库断了")
	tx := &spyTx{scanErr: boom}
	_, err := issueTicketTx(context.Background(), tx, &credential.Service{}, ticketTestTenant,
		TicketOptions{Out: "x", MaxUses: 1, TTLMinutes: 60, Note: "note", Group: "build"})
	if !errors.Is(err, boom) {
		t.Fatalf("得到 %v（%T），要的是数据库的那个错误原样传出来", err, err)
	}
	if _, isDomain := domain.AsError(err); isDomain {
		t.Error("数据库的错不该变成业务上的错")
	}
	if strings.Join(tx.calls, ",") != "QueryRow" {
		t.Errorf("事务上的语句 %v，要的是只查一次工位组", tx.calls)
	}
}

// 签得成的那条路：给了 --group 就先按名字找组（名字换成小写去查），找到的组的编号、--hostname、备注与次数
// 都交给凭证服务；事务上的先后是找组 → 核对租户 → 核对组 → 写票据 → 记审计（三写一读）。不给 --group 就不找组、
// 也不核对组，票据签给租户的默认组。
func TestIssueTicketHandsGroupAndHostnameToTheService(t *testing.T) {
	groupID := "22222222-2222-4222-8222-222222222222"
	host := "worker-a"
	cases := map[string]struct {
		group string
		rows  []pgx.Row
		calls string
		where string
	}{
		"按名字指定组": {
			group: "BUILD",
			rows:  []pgx.Row{groupRow{id: groupID}, okRow{}, okRow{}, chainHeadRow{}},
			calls: "QueryRow,QueryRow,QueryRow,Exec,Exec,QueryRow,Exec,Exec",
			where: "工位组 build",
		},
		"不给组，进默认组": {
			rows:  []pgx.Row{okRow{}, chainHeadRow{}},
			calls: "QueryRow,Exec,Exec,QueryRow,Exec,Exec",
			where: "租户的默认组",
		},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			tx := &spyTx{rows: c.rows}
			issued, err := issueTicketTx(context.Background(), tx, &credential.Service{}, ticketTestTenant,
				TicketOptions{Out: "x", MaxUses: 3, TTLMinutes: 30, Note: "ops", Group: c.group, Hostname: &host})
			if err != nil {
				t.Fatalf("签票据：%v", err)
			}
			if issued.TicketID == "" || issued.Secret == "" {
				t.Error("票据的编号或明文是空的")
			}
			if issued.Hostname == nil || *issued.Hostname != host || issued.MaxUses != 3 || issued.TTLMinutes != 30 {
				t.Errorf("票据的说明不对：max_uses=%d，ttl=%d，主机名 %v", issued.MaxUses, issued.TTLMinutes, issued.Hostname)
			}
			if got := strings.Join(tx.calls, ","); got != c.calls {
				t.Fatalf("事务上的调用 %s，要的是 %s", got, c.calls)
			}
			// 写票据的是第一条写语句：带着主机名、备注、次数与租户，库里只有票据的哈希、没有明文；组的编号
			// 只在指定了组的时候有
			insert := argTexts(tx.writes[0].args)
			for _, want := range []string{host, "ops", "3", ticketTestTenant} {
				if !slices.Contains(insert, want) {
					t.Errorf("写票据的语句里没有 %q：%s", want, strings.Join(insert, " "))
				}
			}
			if slices.Contains(insert, issued.Secret) {
				t.Error("票据明文被写进了库")
			}
			if slices.Contains(insert, groupID) != (c.group != "") {
				t.Errorf("写票据的语句里组的编号不对：%s", strings.Join(insert, " "))
			}
			if c.group != "" {
				// 找组的那条语句用的是小写的名字；凭证服务拿到的就是找到的那个组，审计里也记着它
				if lookup := strings.Join(argTexts(tx.queries[0].args), " "); strings.Contains(lookup, "BUILD") ||
					!strings.Contains(lookup, "build") {
					t.Errorf("按名字找组的语句 %q，要的是不分大小写地查", lookup)
				}
				if !slices.Contains(argTexts(tx.queries[2].args), groupID) {
					t.Errorf("核对组的语句里没有找到的组的编号：%s", strings.Join(argTexts(tx.queries[2].args), " "))
				}
				if event := strings.Join(argTexts(tx.writes[2].args), " "); !strings.Contains(event, groupID) {
					t.Errorf("审计记录里没有组的编号：%s", event)
				}
			}
			wantLine := "票据已写入 x（max_uses=3，ttl=30 分钟，登记后进" + c.where + "，只限主机名 worker-a，ticket_id=" +
				issued.TicketID + "）"
			if got := issued.Line("x"); got != wantLine {
				t.Errorf("输出那一行不对\n得到：%s\n想要：%s", got, wantLine)
			}
		})
	}
}
