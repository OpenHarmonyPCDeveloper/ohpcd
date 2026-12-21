package livesmoke

// control issue-ticket：经控制面的服务层签一张工位注册票据。
// 票据明文只写进 --out 指的那个新文件（0600），不进任何输出。配置与数据库的读取在 cmd 那一层，
// 与 control 子命令共用；这里只有签票据与写文件两段。

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/credential"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/worker_groups"
)

// TicketOptions 是 `control issue-ticket` 解析好的参数。
type TicketOptions struct {
	Out        string  // 票据明文写入的文件；必须是新文件
	Owner      string  // 文件属主（用户名）；空 = 当前用户
	MaxUses    int     // 这张票据能登记几次
	TTLMinutes int     // 有效期（分钟）
	Group      string  // 用这张票据登记的工位进哪个工位组（按名字找，不分大小写）；空 = 租户的默认组
	Note       string  // 签发备注（票据的 created_by）
	Hostname   *string // 只能用来登记这个主机名；nil = 不限定
}

// IssuedTicket 是签出来的票据。Secret 只在这里出现一次，库里只有它的哈希。
type IssuedTicket struct {
	TicketID   string
	Secret     string
	GroupName  string // 空 = 签给租户的默认组
	MaxUses    int
	TTLMinutes int
	Hostname   *string
}

// DBOpenError：连不上数据库（连接串、网络、数据库拒绝连接）。Err 里可能带着地址，调用方不要原样打印。
type DBOpenError struct {
	Err error
}

func (e *DBOpenError) Error() string { return "连不上数据库" }
func (e *DBOpenError) Unwrap() error { return e.Err }

// IssueTicket：一个事务里先按名字找工位组（给了 --group 的话），再经服务层签票据。
// 业务上的问题（组不存在、参数不合法）返回 *domain.Error；别的错误是连库或写库失败。
func IssueTicket(ctx context.Context, pool *pgxpool.Pool, cred *credential.Service, tenantID string, opts TicketOptions) (*IssuedTicket, error) {
	var issued *IssuedTicket
	err := control.InTx(ctx, pool, func(tx pgx.Tx) error {
		var err error
		issued, err = issueTicketTx(ctx, tx, cred, tenantID, opts)
		return err
	})
	if err != nil {
		return nil, err
	}
	return issued, nil
}

// issueTicketTx：事务里的那一段。校验不过的错都在写库之前抛出（服务层自己校验）。
func issueTicketTx(ctx context.Context, tx pgx.Tx, cred *credential.Service, tenantID string, opts TicketOptions) (*IssuedTicket, error) {
	issued := &IssuedTicket{MaxUses: opts.MaxUses, TTLMinutes: opts.TTLMinutes, Hostname: opts.Hostname}
	var groupID *string
	if opts.Group != "" {
		group, err := worker_groups.GroupNamed(ctx, tx, tenantID, opts.Group)
		if err != nil {
			return nil, err
		}
		id := pyStr(group.Vals["group_id"])
		groupID = &id
		issued.GroupName = pyStr(group.Vals["name"])
	}
	note := opts.Note
	ticket, err := cred.CreateJoinTicket(ctx, tx, tenantID, opts.MaxUses,
		time.Duration(opts.TTLMinutes)*time.Minute, &note, groupID, opts.Hostname)
	if err != nil {
		return nil, err
	}
	issued.TicketID, issued.Secret = ticket.TicketID, ticket.Secret
	return issued, nil
}

// IssueTicketDB：连库、签票据、断开。连不上库返回 *DBOpenError。
func IssueTicketDB(ctx context.Context, dbURL string, cred *credential.Service, tenantID string, opts TicketOptions) (*IssuedTicket, error) {
	pool, err := control.OpenPool(ctx, dbURL)
	if err != nil {
		return nil, &DBOpenError{Err: err}
	}
	defer pool.Close()
	return IssueTicket(ctx, pool, cred, tenantID, opts)
}

// Line 是签发成功后打到 stdout 的那一行（写法沿用签发脚本的那一行，路径按 filepath.Clean 规整）。
func (t *IssuedTicket) Line(out string) string {
	where := "租户的默认组"
	if t.GroupName != "" {
		where = "工位组 " + t.GroupName
	}
	host := "主机名不限，"
	if t.Hostname != nil {
		host = fmt.Sprintf("只限主机名 %s，", *t.Hostname)
	}
	return fmt.Sprintf("票据已写入 %s（max_uses=%d，ttl=%d 分钟，登记后进%s，%sticket_id=%s）",
		filepath.Clean(out), t.MaxUses, t.TTLMinutes, where, host, t.TicketID)
}

// TicketOwner 是 --owner 解析出来的属主。
type TicketOwner struct {
	UID, GID int
}

// ResolveOwner 把 --owner 的用户名换成 uid / gid；没给 --owner（空串）返回 nil。
func ResolveOwner(name string) (*TicketOwner, error) {
	if name == "" {
		return nil, nil
	}
	u, err := user.Lookup(name)
	if err != nil {
		return nil, err
	}
	uid, err := strconv.Atoi(u.Uid)
	if err != nil {
		return nil, fmt.Errorf("用户 %s 的 uid %q 不是整数", name, u.Uid)
	}
	gid, err := strconv.Atoi(u.Gid)
	if err != nil {
		return nil, fmt.Errorf("用户 %s 的 gid %q 不是整数", name, u.Gid)
	}
	return &TicketOwner{UID: uid, GID: gid}, nil
}

// ErrTicketFileExists：--out 指的文件已经有了。票据明文不覆盖现成的文件，也不往符号链接里写。
var ErrTicketFileExists = errors.New("文件已经存在")

// TicketFileExists：--out 指的位置上已经有东西。签票据之前先看一眼，免得票签出来了却没处写。
// 判断不了的（比如上级目录读不了）也算已经有。
func TicketFileExists(path string) bool {
	_, err := os.Lstat(path)
	return !errors.Is(err, fs.ErrNotExist)
}

// WriteTicketFile 把票据明文写进一个新文件：上级目录不存在就建出来；文件只新建（已经存在或是符号链接
// 都拒绝，返回 ErrTicketFileExists），权限 0600，落盘之后再返回。
func WriteTicketFile(path, secret string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	// O_EXCL：只新建，不截断，也不跟着符号链接走
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		if errors.Is(err, fs.ErrExist) {
			return ErrTicketFileExists
		}
		return err
	}
	defer f.Close()
	if _, err := f.WriteString(secret); err != nil {
		return err
	}
	// 新建时的权限会被 umask 收窄；这里再明确设一次
	if err := f.Chmod(0o600); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return nil
}

// GiveTicketFileTo：把写好的票据文件交给 owner（改属主）。owner 为 nil 时不做事。改属主只有类 Unix 系统支持，
// 而且要是 root 才能改给别人；改不了时返回错误，这时文件已经写好了。
func GiveTicketFileTo(path string, owner *TicketOwner) error {
	if owner == nil {
		return nil
	}
	return os.Chown(path, owner.UID, owner.GID)
}
