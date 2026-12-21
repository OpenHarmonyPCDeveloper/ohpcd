// Package entry：发行入口的程序入口与子命令分发（设计文档 docs/server-split.md 第 7.1 节）。
//
// ohpcd-scheduler：后台服务——控制面 + 接入层 + 验收器，一个二进制、三个 systemd 单元：
//
//	ohpcd-scheduler ingress   接入层（AtomGit webhook → 控制面的 run，结果回写 PR 评论）
//	ohpcd-scheduler control   控制面（Runner 协议服务端、run 编排、验收、管理接口）
//	ohpcd-scheduler verifier  验收器独立进程（读待验收的任务、写证据，结论交回控制面的内部接口）
//
// 三个单元各用各的环境变量前缀（OHPCD_WEBHOOK_* / OHPCD_CONTROL_*；验收器与控制面同一套配置），同一个二进制。
// 另有不起服务的小命令：export-routes（路由登记清单）、smoke（冒烟、签令牌）与 control issue-ticket（签工位注册票据），
// 见 export_routes.go、smoke.go、issue_ticket.go。
//
// 这个构建装的是内核与 CI。带 AI 的构建（另有说明，不公开）调用同一个 Run，多交来一个功能包的登记函数。
//
// 退出码：0 正常；2 用法错；4 配置错（启动即校验，不回显任何值）；1 运行错。
package entry

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-ci"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/version"
)

// extraFeatures：这个构建里登记的功能包的登记函数，按登记的先后：调用方带来的功能包在前，CI 在后（见 Run）。
// 控制面装配、迁移、验收规则与路由登记清单都按它算。
var extraFeatures []app.FeatureFunc

// Run：程序入口。args 是去掉程序名之后的参数；返回退出码（见文件头的约定）。
//
// extra 是调用方带来的功能包的登记函数（app.FeatureFunc）。它们先登记，CI 最后登记：先登记的排在前面——并进路由表时
// 功能包之间的先后、周期工作的先后、关停时收回资源的先后（倒过来）都按登记的先后，带 AI 的构建里 AI 在前、CI 在后。
func Run(args []string, stdout, stderr io.Writer, extra ...app.FeatureFunc) int {
	extraFeatures = append(append([]app.FeatureFunc{}, extra...), ci.Feature)
	return run(args, stdout, stderr)
}

func usage(w io.Writer) {
	fmt.Fprint(w, `ohpcd-scheduler —— OHPCD 后台服务（控制面 + 接入层 + 验收器）

用法：
  ohpcd-scheduler ingress [--check]   接入层：读环境变量 OHPCD_WEBHOOK_*，起 HTTP 服务与后台循环
                                      --check  只做启动校验（配置 + 小库），不起服务
  ohpcd-scheduler control [--check | --migrate] [--host 地址] [--port 端口]
                                      控制面：读环境变量 OHPCD_CONTROL_*，连库、接线，起 HTTP 服务与周期循环
                                      --check   只做启动校验（配置 + 连库 + 接线），不起服务
                                      --migrate 把还没登记的迁移应用到数据库后退出，不起服务（升级脚本用）
                                      --host / --port  监听地址；--port 不给就用配置里的 port
                                      control issue-ticket --out 文件 [选项]   签一枚工位注册票据后退出（运维用）
  ohpcd-scheduler smoke <control | ingress | simulate | token> [选项]
                                      冒烟与签令牌的小工具，不启动服务（见 docs/smoke.md）：
                                      control   控制面冒烟：建 run、等工位执行、核对结果，33 个场景
                                      ingress   接入层冒烟：模拟 AtomGit 事件，核对验签到回写的整条链，43 项
                                      simulate  送一个事件进控制面并等它跑完，结论按 JSON 输出
                                      token     签一枚管理员门户令牌（只写标准输出）
  ohpcd-scheduler export-routes [--out 文件]
                                      按这个构建里登记的路由写出路由登记清单（门户的转发白名单按它生成），
                                      写到标准输出或 --out 指定的文件；不连库（见 docs/control-routes-format.md）
  ohpcd-scheduler verifier [--once] [--dry-run]
                                      验收器独立进程：读环境变量 OHPCD_CONTROL_*，连库，按间隔验收待验收的任务，
                                      结论交回控制面的内部接口
                                      --once     只跑一轮就退出（有任务出错返回 1）
                                      --dry-run  只打印配置摘要，不连库
  ohpcd-scheduler version             版本
`)
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		usage(stderr)
		return 2
	}
	switch args[0] {
	case "version":
		fmt.Fprintf(stdout, "ohpcd-scheduler %s (commit %s, built %s)\n", version.Version, orDash(version.Commit), orDash(version.Date))
		return 0
	case "ingress":
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		return runIngress(ctx, args[1:], stdout, stderr)
	case "control":
		ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		return runControl(ctx, args[1:], stdout, stderr)
	case "smoke":
		// 冒烟命令都是跑完就退出的小工具，不需要管信号
		return runSmoke(args[1:], stdout, stderr)
	case "export-routes":
		return runExportRoutes(args[1:], stdout, stderr)
	case "verifier":
		// 验收器自己管信号：收到之后要跑完当前这一轮再退出，不靠取消 ctx
		return runVerifier(context.Background(), args[1:], stdout, stderr)
	case "help", "-h", "--help":
		usage(stdout)
		return 0
	}
	fmt.Fprintf(stderr, "ohpcd-scheduler: 不认识的子命令 %q\n\n", args[0])
	usage(stderr)
	return 2
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

// ingressLogOutput：接入层的日志写到哪（Python 的 logging 默认写 stderr）。测试换成缓冲区。
var ingressLogOutput io.Writer = os.Stderr

// runIngress：接入层子命令。ctx 结束（收到 SIGINT / SIGTERM）就收摊退出。
func runIngress(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("ingress", flag.ContinueOnError)
	fs.SetOutput(stderr)
	check := fs.Bool("check", false, "只做启动校验，不起服务")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "用法：ohpcd-scheduler ingress [--check]")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 多出来的参数 %q\n", fs.Arg(0))
		return 2
	}
	cfg, err := ci.LoadIngressConfig(os.LookupEnv)
	if err != nil {
		fmt.Fprintln(stderr, "ohpcd-scheduler: 配置不对：")
		var joined interface{ Unwrap() []error }
		if errors.As(err, &joined) {
			for _, e := range joined.Unwrap() {
				fmt.Fprintln(stderr, "  - "+e.Error())
			}
		} else {
			fmt.Fprintln(stderr, "  - "+err.Error())
		}
		return 4
	}
	// 接入层的日志（含启动告警）写到 ingressLogOutput
	rt, err := ci.NewIngressRuntimeLoggingTo(cfg, ingressLogOutput)
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: %v\n", err)
		return 4
	}
	if *check {
		fmt.Fprintf(stdout, "配置可用：env=%s forge=%s listen=%s db=%s loops=%v scheduler=%v（值不回显）\n",
			cfg.Env, cfg.ForgeMode, net.JoinHostPort(cfg.Host, strconv.Itoa(cfg.Port)), cfg.DBPath, cfg.LoopsEnabled,
			cfg.SchedulerEnabled)
		rt.Stop()
		return 0
	}
	ln, err := net.Listen("tcp", net.JoinHostPort(cfg.Host, strconv.Itoa(cfg.Port)))
	if err != nil {
		rt.Stop()
		fmt.Fprintf(stderr, "ohpcd-scheduler: 监听 %s 失败: %v\n", net.JoinHostPort(cfg.Host, strconv.Itoa(cfg.Port)), err)
		return 1
	}
	return serveIngress(ctx, rt, ln, stderr)
}

// 接入层 HTTP 服务一级的超时（见 newIngressServer）。
const (
	ingressReadHeaderTimeout = 10 * time.Second  // 请求头必须在这么长时间内发完
	ingressIdleTimeout       = 120 * time.Second // 两条请求之间空闲这么久的连接关掉
)

// newIngressServer：接入层的 HTTP 服务。慢速连接（发得很慢、发到一半不发了）靠这三道时限挡住，各管一段：
//
//   - ReadHeaderTimeout（10 秒）：请求头必须发完。请求头都很小，正常的客户端一瞬间就发完了；一个字节一个字节地挤着
//     发的连接最多占 10 秒。
//   - IdleTimeout（120 秒）：两条请求之间空闲超过它的连接关掉，空连接堆不起来。
//   - 请求体（60 秒）与处理器返回之后收尾没读完的请求体（5 秒）：按请求限时，在接入层里（CI 的 ingress 包的
//     bodyReadTimeout、bodyDrainGrace）——只有读请求体的那几步知道自己在等请求体。
//
// 服务一级的 ReadTimeout、WriteTimeout 有意不设：
//   - WriteTimeout 从请求头读完起一直管到应答写完，等于给应答限时；取源码包（GET /v1/repos/archive）的应答是一个
//     最长要传 10 分钟的 tar.gz 流（接入层的 archiveTimeout），比它短的值都会截断正常的下载，比它长的值
//     又起不到保护作用。慢慢读应答的客户端最多也就占住这么长时间（到时 git 被杀、应答结束）。
//   - ReadTimeout 是「从请求的第一个字节到请求体读完」的整段时间，不分路由、不分请求头发完了没有；请求体这一段
//     已经按请求限时（见上），比它更精细。它还依赖标准库怎么定起算点：长连接上两条请求之间空闲的时间算不算，
//     各版本并不一样（算进去的话，空闲久了的连接上带请求体的请求会被截断）。
func newIngressServer(rt *ci.IngressRuntime) *http.Server {
	return &http.Server{
		Handler:           rt.Handler(),
		ReadHeaderTimeout: ingressReadHeaderTimeout,
		IdleTimeout:       ingressIdleTimeout,
		ErrorLog:          nil,
	}
}

// serveIngress：在已经拿到的监听上起 HTTP 服务与后台循环，ctx 结束后 5 秒内收摊。
// 退出码 0；HTTP 服务自己出错退出（不是 ctx 结束引起的）才是 1。
func serveIngress(ctx context.Context, rt *ci.IngressRuntime, ln net.Listener, stderr io.Writer) int {
	srv := newIngressServer(rt)
	rt.Start(ctx)
	fmt.Fprintf(stderr, "ohpcd-scheduler ingress 监听 %s\n", ln.Addr())
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := srv.Shutdown(shutdownCtx); err != nil {
			_ = srv.Close()
		}
	}()
	serveErr := srv.Serve(ln)
	rt.Stop()
	if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
		fmt.Fprintf(stderr, "ohpcd-scheduler: HTTP 服务退出: %v\n", serveErr)
		return 1
	}
	return 0
}
