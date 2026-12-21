package entry

// control issue-ticket：签一枚工位注册票据。配置（连接库、JWT 密钥）
// 与 control 子命令同一套环境变量 OHPCD_CONTROL_*；租户取环境变量 OHPCD_CONTROL_DEFAULT_TENANT_ID。票据经控制面
// 的服务层签发（internal/livesmoke），明文只写进 --out 指的那个新文件（0600），不进任何输出。
//
// 退出码：0 签好并写好；2 用法错、租户没配、签不出（工位组不存在、参数不合法）、--out 指的文件已经有了；
// 4 配置不对、连不上数据库；1 其它运行错（文件写不进去、属主改不了）。

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/credential"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/domain"
	"github.com/OpenHarmonyPCDeveloper/ohpcd/livesmoke"
)

// ticketTenantEnv：租户的环境变量（只认进程环境变量里的这一个）。
const ticketTenantEnv = "OHPCD_CONTROL_DEFAULT_TENANT_ID"

// issueTicket：签票据的全部工作——连库、签发、断开。生产用 livesmoke.IssueTicketDB；单测换桩，不连库。
var issueTicket = func(ctx context.Context, dbURL string, cred *credential.Service, tenantID string,
	opts livesmoke.TicketOptions) (*livesmoke.IssuedTicket, error) {
	return livesmoke.IssueTicketDB(ctx, dbURL, cred, tenantID, opts)
}

// runIssueTicket：control 子命令的 issue-ticket 分支。参数与起服务的那些不是一套，所以单独解析。
func runIssueTicket(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("control issue-ticket", flag.ContinueOnError)
	fs.SetOutput(stderr)
	out := fs.String("out", "", "票据明文写入的文件（必须是新文件；权限 0600）")
	owner := fs.String("owner", "", "文件属主（用户名），默认当前用户")
	maxUses := fs.Int("max-uses", 1, "这张票据能登记几次")
	ttlMinutes := fs.Int("ttl-minutes", 60, "有效期（分钟）")
	group := fs.String("group", "", "工位组的名字（不分大小写）；不给 = 租户的默认组")
	note := fs.String("note", "ohpcd-scheduler control issue-ticket", "签发备注（审计记录里的 created_by）")
	hostname := fs.String("hostname", "", "这张票据只能用来登记这个主机名；不给 = 不限定")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "用法：ohpcd-scheduler control issue-ticket --out 文件 [--owner 用户名] [--max-uses 次数] [--ttl-minutes 分钟] [--group 组名] [--hostname 主机名] [--note 备注]")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 多出来的参数 %q\n", fs.Arg(0))
		return 2
	}
	if *out == "" {
		return usageFault(fs, stderr, "必须给 --out")
	}
	// 租户：只认这一个环境变量，没设就不往下走（不连库）
	tenantID := os.Getenv(ticketTenantEnv)
	if tenantID == "" {
		fmt.Fprintln(stderr, ticketTenantEnv+" 未设置")
		return 2
	}
	settings, err := app.LoadSettings(extraFeatures...)
	if err != nil {
		printConfigError(stderr, err)
		return 4
	}
	// 下面两步都在签票据之前：票签出来了却没处写、或者改不了属主，等于白白多出一张有效的票据
	if livesmoke.TicketFileExists(*out) {
		return usageFault(fs, stderr, "%s 已经有了，不覆盖；换一个文件名", *out)
	}
	ownerID, err := livesmoke.ResolveOwner(*owner)
	if err != nil {
		return usageFault(fs, stderr, "--owner %s：找不到这个用户", *owner)
	}
	opts := livesmoke.TicketOptions{
		Out: *out, MaxUses: *maxUses, TTLMinutes: *ttlMinutes, Group: *group, Note: *note,
	}
	// --hostname 给了才限定主机名（给了空串也照样交给服务层去拒）
	if flagGiven(fs, "hostname") {
		host := *hostname
		opts.Hostname = &host
	}
	ticket, err := issueTicket(ctx, settings.DBURL, app.CredentialService(settings), tenantID, opts)
	if err != nil {
		var openErr *livesmoke.DBOpenError
		switch {
		case errors.As(err, &openErr):
			// 原因只报粗分类，不带地址、账号、连接串
			fmt.Fprintf(stderr, "ohpcd-scheduler: 连不上数据库%s\n", control.DBFailureReason(openErr.Err))
			return 4
		case domainError(err):
			// 组不存在、参数不合法之类：说清原因就好
			fmt.Fprintf(stderr, "签发失败：%s\n", err)
			return 2
		}
		fmt.Fprintf(stderr, "ohpcd-scheduler: 签发票据出错: %v\n", err)
		return 1
	}
	if err := livesmoke.WriteTicketFile(*out, ticket.Secret); err != nil {
		if errors.Is(err, livesmoke.ErrTicketFileExists) {
			fmt.Fprintf(stderr, "ohpcd-scheduler: %s 在签票据的过程中被建了出来，票据没有写入（ticket_id=%s）\n", *out, ticket.TicketID)
		} else {
			fmt.Fprintf(stderr, "ohpcd-scheduler: 票据写不进 %s（ticket_id=%s）: %v\n", *out, ticket.TicketID, err)
		}
		return 1
	}
	if err := livesmoke.GiveTicketFileTo(*out, ownerID); err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 票据已写入 %s，但文件属主没改成 %s（ticket_id=%s）: %v\n", *out, *owner, ticket.TicketID, err)
		return 1
	}
	fmt.Fprintln(stdout, ticket.Line(*out))
	return 0
}

// domainError：err 是不是控制面业务上的错（*domain.Error）。
func domainError(err error) bool {
	_, ok := domain.AsError(err)
	return ok
}
