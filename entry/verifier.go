package entry

// 验收器子命令（verifier）：独立进程形态的验收器。
//
// 读环境变量 OHPCD_CONTROL_*（与控制面同一套配置里的库名、产物目录、扫描间隔、内部令牌），每 verifier_interval_seconds
// 一轮：读出待验收的任务、验收、写证据与审计，结论经上报客户端交给控制面的内部接口（POST /internal/verifications）。
// 本进程连库用的是 ohpcd_verifier 角色（deploy/verifier-role.sql），写不了 tasks——状态推进只在控制面。
//
//	ohpcd-scheduler verifier              常驻
//	ohpcd-scheduler verifier --once       只跑一轮就退出（冒烟 / 排障；有任务出错返回 1）
//	ohpcd-scheduler verifier --dry-run    只打印配置摘要，不连库
//
// 不变量：内部令牌只进请求头；启动打印的配置摘要不含任何密钥（数据库口令也不打印）；一轮失败只记日志，进程不退出；
// 收到 SIGINT / SIGTERM 后跑完当前这一轮再退出。
//
// 退出码沿用文件头的约定：用法错 2；配置不对（含内部令牌没配）、连不上库是 4；--once 跑完有任务出错是 1。
// 启动时就连库并探活，连不上以 4 退出。

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/domain"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/storage"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/verifier"
)

// verifierPoolConns：验收器连接池的上限。一轮里同时用到两条连接：一条开着事务读待验收清单，另一条写每个任务的证据。
// ohpcd_verifier 角色的 CONNECTION LIMIT 是 5。
const verifierPoolConns int32 = 2

// verifierBackend：一轮验收需要的东西。生产实现是「连接池 + 产物目录 + 上报客户端」；单测换成桩。
type verifierBackend interface {
	// Round：跑一轮。结束时不会有连接还占着。
	Round(ctx context.Context) (verifier.Stats, error)
	Close()
}

// openVerifierBackend：按配置把一轮验收要用的东西备齐——连库并探活（连不上就起不来），解析产物目录。
var openVerifierBackend = func(ctx context.Context, settings *control.Settings, reporter *verifier.Reporter) (verifierBackend, error) {
	pool, err := control.OpenPoolWithLimit(ctx, settings.DBURL, verifierPoolConns)
	if err != nil {
		return nil, control.DBUnreachable(err)
	}
	store, err := storage.NewArtifactStore(settings.ArtifactDir)
	if err != nil {
		pool.Close()
		return nil, err
	}
	hostname, _ := verifierHostname()
	return &poolBackend{pool: pool, store: store, verifierID: hostname, commit: reporter.Commit}, nil
}

// verifierHostname：主机名——验收器在证据与审计里的署名。取不到按空串（一轮会报 verifier_invalid_id）。
var verifierHostname = os.Hostname

// poolBackend：真的实现。
type poolBackend struct {
	pool       *pgxpool.Pool
	store      *storage.ArtifactStore
	verifierID string
	commit     verifier.CommitFunc
}

func (b *poolBackend) Round(ctx context.Context) (verifier.Stats, error) {
	return verifierRound(ctx, b.pool, b.store, b.verifierID, b.commit)
}

func (b *poolBackend) Close() { b.pool.Close() }

// verifierRound：跑一轮。
// 这里的事务只用来读待验收清单（RunOnce 在独立进程形态下不提交它）；每个任务的证据由 Service 另开事务写完即提交。
func verifierRound(ctx context.Context, pool *pgxpool.Pool, store verifier.ArtifactGetter, verifierID string, commit verifier.CommitFunc) (verifier.Stats, error) {
	svc := &verifier.Service{Pool: pool}
	var stats verifier.Stats
	err := control.InTx(ctx, pool, func(tx pgx.Tx) error {
		var err error
		stats, err = svc.RunOnce(ctx, tx, store, verifierID, commit)
		return err
	})
	return stats, err
}

// runVerifier：验收器子命令。收不到 ctx 的取消（调用方给的是 context.Background()）：停止只走信号那一条路，
// 跑完当前这一轮再退出。
func runVerifier(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("verifier", flag.ContinueOnError)
	fs.SetOutput(stderr)
	once := fs.Bool("once", false, "只跑一轮就退出")
	dryRun := fs.Bool("dry-run", false, "只打印配置摘要，不连库")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "用法：ohpcd-scheduler verifier [--once] [--dry-run]")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 多出来的参数 %q\n", fs.Arg(0))
		return 2
	}

	settings, err := app.LoadSettings(extraFeatures...)
	if err != nil {
		printConfigError(stderr, err)
		return 4
	}
	setLogging(settings.LogLevel, logOutput)
	// 验收规则按与控制进程相同的来源登记（内核的四条之外，这个构建里装了哪些功能包的规则）；登记不合规时不启动
	if err := app.RegisterVerdictRules(extraFeatures...); err != nil {
		fmt.Fprintln(stderr, "ohpcd-scheduler:", err)
		return 4
	}
	// 启动摘要里不能出现密钥配置项的值（与控制进程的启动摘要是同一套核对，内核的 control.CheckMasked）：出现了就不启动
	if err := control.CheckMasked("验收器的启动摘要", verifierSummary(settings), control.Lookup()); err != nil {
		printConfigError(stderr, err)
		return 4
	}
	fmt.Fprintln(stdout, verifierSummary(settings))
	if *dryRun {
		return 0
	}
	// 令牌缺失在这里就报：带病启动的验收器只会堆积证据、永远推进不了状态
	reporter, err := verifier.NewReporter(controlBaseURL(settings.Port), settings.InternalToken, nil, 0)
	if err != nil {
		printConfigError(stderr, err)
		return 4
	}
	backend, err := openVerifierBackend(ctx, settings, reporter)
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: %v\n", err)
		return 4
	}
	defer backend.Close()

	// 两种形态都先接管信号：信号只表示「跑完这一轮就退出」，不会打断正在进行的这一轮
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(stop)

	if *once {
		stats, roundErr := backend.Round(context.Background())
		if roundErr != nil {
			fmt.Fprintf(stderr, "verifier 失败: %s\n", failureText(roundErr))
			return 1
		}
		fmt.Fprintf(stdout, "verifier 一轮结束: %s\n", statsText(stats))
		if stats.Errors > 0 {
			return 1
		}
		return 0
	}
	// 常驻时另起一条连接听数据库的事件通知：工位把结果报给接口进程，验收器在这个进程里，靠它立刻知道
	// 有任务待验收。定时的那一轮照旧，监听断开的那段时间里按间隔扫描
	return verifierForever(
		stop, time.Duration(max(1, settings.VerifierIntervalSeconds))*time.Second, backend,
		verifierWake(context.Background(), settings.DBURL),
	)
}

// listenWake：数据库事件监听（control.ListenWake）。单测换成桩。
var listenWake = control.ListenWake

// verifierWake：起一条数据库事件监听，有任务上报结果时往交出的通道里放一个信号——验收器收到就不等定时的
// 间隔，立刻开始下一轮。最多留一个信号，不叠加：一轮会把库里所有待验收的任务都过一遍。ctx 结束后监听退出。
// 「有任务入库」的通知不归验收器管，交出去的通道不为它动。
func verifierWake(ctx context.Context, dbURL string) <-chan struct{} {
	wake := make(chan struct{}, 1)
	go listenWake(ctx, dbURL, func(kind string) {
		if kind != control.WakeTaskVerifying {
			return
		}
		select {
		case wake <- struct{}{}:
		default:
		}
	}, nil)
	return wake
}

// verifierForever：一轮失败只记日志；收到停止信号后跑完当前这一轮再退出。返回 0。
// 两轮之间最多等 interval；这期间 wake 来了（有任务上报了结果）就不等了。wake 可以是 nil（测试：只按间隔）。
func verifierForever(stop <-chan os.Signal, interval time.Duration, backend verifierBackend, wake <-chan struct{}) int {
	for {
		select {
		case <-stop:
			return 0
		default:
		}
		stats, err := backend.Round(context.Background())
		switch {
		case err != nil:
			// 一轮的异常不能杀死常驻循环
			slog.Error("verifier round failed", "err", failureText(err))
		case stats.Checked > 0:
			slog.Info("verifier round: " + statsText(stats))
		default:
			// 没有任务时保持安静：每 10 秒一行「0 个任务」只是噪音
			slog.Debug("verifier round: " + statsText(stats))
		}
		timer := time.NewTimer(interval)
		select {
		case <-stop:
			timer.Stop()
			return 0
		case <-wake:
			timer.Stop()
		case <-timer.C:
		}
	}
}

// controlBaseURL：控制面与本进程同机部署，内部接口只听回环地址。
func controlBaseURL(port int) string {
	return fmt.Sprintf("http://127.0.0.1:%d", port)
}

// dbTarget：只给出主机 / 端口 / 库名——口令永不进日志。解析不了就不显示，但不能因此起不来。
// 主机 / 端口 / 库名缺一个记 ?；端口不是数字算解析不了。
func dbTarget(dbURL string) string {
	u, err := url.Parse(dbURL)
	if err != nil || hasBadPort(u.Host) {
		return "unparsed"
	}
	host, name := u.Hostname(), strings.TrimPrefix(u.Path, "/")
	if port := u.Port(); port != "" {
		host += ":" + port
	}
	if host == "" {
		host = "?"
	}
	if name == "" {
		name = "?"
	}
	return host + "/" + name
}

// hasBadPort：主机后面挂着端口却不是数字（如 127.0.0.1:abc）。url.Parse 不挑这个（u.Port() 只给空串），要在这里判。
func hasBadPort(host string) bool {
	if strings.HasPrefix(host, "[") {
		i := strings.IndexByte(host, ']')
		if i < 0 {
			return false
		}
		host = host[i+1:]
	}
	if !strings.HasPrefix(host, ":") {
		return false
	}
	return !allDigits(host[1:])
}

func allDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// verifierSummary：启动时打印的一行配置摘要（含这个进程判定时用的规则，按次序）。不含任何密钥。
func verifierSummary(s *control.Settings) string {
	tokenState := "未配置"
	if s.InternalToken != nil && *s.InternalToken != "" {
		tokenState = "已配置"
	}
	hostname, err := verifierHostname()
	if err != nil {
		hostname = ""
	}
	return fmt.Sprintf("verifier 启动: env=%s verifier_id=%s ruleset=%s rules=%s db=%s artifacts=%s interval=%ds control=%s internal_token=%s",
		s.Env, hostname, verifier.RulesetVersion, strings.Join(verifier.RuleNames(), ","), dbTarget(s.DBURL), s.ArtifactDir, s.VerifierIntervalSeconds,
		controlBaseURL(s.Port), tokenState)
}

// statsText：Stats 的一行写法——{'checked': 1, 'passed': 1, 'failed': 0, 'errors': 0}。
func statsText(s verifier.Stats) string {
	return fmt.Sprintf("{'checked': %d, 'passed': %d, 'failed': %d, 'errors': %d}", s.Checked, s.Passed, s.Failed, s.Errors)
}

// failureText：失败原因的一行写法——业务错误是「码： 文案」，其余是原文。
func failureText(err error) string {
	var e *domain.Error
	if errors.As(err, &e) {
		return e.Code + ": " + e.Message
	}
	return err.Error()
}
