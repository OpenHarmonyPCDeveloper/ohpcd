package entry

// 控制面子命令（control）：读环境变量 OHPCD_CONTROL_*（当前目录有 .env 也认，同 pydantic-settings），
// 连库、接线、监听，起周期循环；ctx 结束（SIGINT / SIGTERM）后收摊退出。
//
// 监听地址与 Python 版一样由命令行给（线上是 uvicorn 的 --host / --port）。OHPCD_CONTROL_PORT 只是配置里的
// 一个字段，Python 版并不拿它监听；这里拿它当 --port 的缺省值，显式传了以传的为准。
//
// 退出码沿用文件头的约定：配置、连库、接线任一不过都是 4（--check 走的是同一段校验）；
// 监听失败或 HTTP 服务自己出错退出是 1。
//
// --migrate 是给升级脚本用的：把还没登记的迁移应用到数据库就退出，不起服务（正常启动从不迁移）。
//
// control issue-ticket 是运维用的小命令：签一枚工位注册票据后退出，不起服务、不进周期循环（见 issue_ticket.go）。

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control"
	"github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/control/app"
)

// controlApp：control 子命令对「装配好的控制面」的全部需求。生产用 app.New，单测换桩。
type controlApp interface {
	Handler() http.Handler
	LoopsEnabled() bool
	// FeatureSummary：启动摘要里属于功能包的几项（app.App.FeatureSummary），拼成「 名字=值 …」；配置自检那一行
	// （--check）与服务启动时「监听」的那一行各有一份。
	FeatureSummary(line app.SummaryLine) string
	// StartupNotices：功能包登记的启动告警（比如配了接入层地址、服务令牌表里却没有回调用的那枚令牌）。只告警，不拒绝启动。
	StartupNotices() []string
	Start(ctx context.Context)
	Close()
}

// newControlApp：装配入口。测试换桩用。调用方带来的功能包（extraFeatures）也在这里装配。
var newControlApp = func(ctx context.Context, settings *control.Settings) (controlApp, error) {
	return app.New(ctx, settings, extraFeatures...)
}

// logOutput：控制面的日志写到哪（Python 的 logging 默认写 stderr）。测试换成 io.Discard。
var logOutput io.Writer = os.Stderr

// migrateDatabase：--migrate 的全部工作——开连接池、应用没登记的迁移、关连接池。带回本次应用的文件名与登记到的
// 最新版本号。生产用 control 的那两个函数；单测换桩，不连库。
//
// 正常启动不迁移（迁移是单独的一步，由发布脚本做）。升级 Go 版单元的脚本在换上新二进制之后、起服务之前，
// 用这个开关把还没登记的迁移补上。应用哪些迁移按登记来（app.MigrationSets）：内核的，加上这个构建里带来的功能包
// （与 newControlApp 装配的是同一批）的。
var migrateDatabase = func(ctx context.Context, dbURL string) (applied []string, latest int, err error) {
	sets, err := app.MigrationSets(extraFeatures...)
	if err != nil {
		return nil, 0, err
	}
	pool, err := control.OpenPool(ctx, dbURL)
	if err != nil {
		return nil, 0, err
	}
	defer pool.Close()
	applied, err = control.Migrate(ctx, pool, sets...)
	if err != nil {
		return applied, 0, err
	}
	versions, err := control.AppliedVersions(ctx, pool)
	if err != nil {
		return applied, 0, err
	}
	// 「已登记到第几版」说的是内核的迁移（版本号 1–999）；功能包的版本号各用一段，不算在内
	for _, v := range versions {
		if v < 1000 {
			latest = v
		}
	}
	return applied, latest, nil
}

// runMigrate：--migrate：应用没登记的迁移，打一行结果（不带任何值）就退出。连不上库或迁移中途失败是 4。
func runMigrate(ctx context.Context, settings *control.Settings, stdout, stderr io.Writer) int {
	applied, latest, err := migrateDatabase(ctx, settings.DBURL)
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 迁移没有完成（失败前已应用 %d 个）: %v\n", len(applied), err)
		return 4
	}
	if len(applied) == 0 {
		fmt.Fprintf(stdout, "迁移完成：没有待应用的迁移；已登记到第 %d 版\n", latest)
		return 0
	}
	fmt.Fprintf(stdout, "迁移完成：本次应用 %d 个（%s）；已登记到第 %d 版\n", len(applied), strings.Join(applied, "、"), latest)
	return 0
}

// runControl：控制面子命令。第一个参数是 issue-ticket 时走签票据的那条支线（参数是另一套）。
func runControl(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) > 0 && args[0] == "issue-ticket" {
		return runIssueTicket(ctx, args[1:], stdout, stderr)
	}
	fs := flag.NewFlagSet("control", flag.ContinueOnError)
	fs.SetOutput(stderr)
	check := fs.Bool("check", false, "只做启动校验（配置 + 连库 + 接线），不起服务")
	migrate := fs.Bool("migrate", false, "把还没登记的迁移应用到数据库，然后退出（不起服务）")
	host := fs.String("host", "127.0.0.1", "监听地址")
	portFlag := fs.Int("port", -1, "监听端口（1..65535）；不给就用配置里的 port")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "用法：ohpcd-scheduler control [--check | --migrate] [--host 地址] [--port 端口]")
		fmt.Fprintln(stderr, "      ohpcd-scheduler control issue-ticket --out 文件 [选项]   签一枚工位注册票据后退出")
		fs.PrintDefaults()
	}
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 多出来的参数 %q\n", fs.Arg(0))
		return 2
	}
	if *check && *migrate {
		fmt.Fprintln(stderr, "ohpcd-scheduler: --check 与 --migrate 不能一起用")
		return 2
	}

	// 装配的第一步：内核的配置与这个构建里各功能包自己的配置一起读、一起校验，错误一起报（不带任何值）
	settings, err := app.LoadSettings(extraFeatures...)
	if err != nil {
		printConfigError(stderr, err)
		return 4
	}
	if *migrate {
		return runMigrate(ctx, settings, stdout, stderr)
	}
	// 监听地址不是回环地址：对外监听时，密钥的硬性要求不管环境是 dev / test / prod 都要满足
	// （同 prod 的那一套检查）。只迁移（--migrate）不起服务，不走这一步。
	if msg := control.ListenFault(settings, *host); msg != "" {
		printConfigError(stderr, &control.ConfigError{Errors: []string{msg}})
		return 4
	}
	port := settings.Port
	if *portFlag >= 0 {
		port = *portFlag
	}
	if port < 1 || port > 65535 {
		fmt.Fprintln(stderr, "ohpcd-scheduler: --port 必须在 1..65535")
		return 2
	}
	setLogging(settings.LogLevel, logOutput)

	a, err := newControlApp(ctx, settings)
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: %v\n", err)
		return 4
	}
	addr := net.JoinHostPort(*host, strconv.Itoa(port))
	if *check {
		// 内核的几项之后是功能包登记的几项（按登记的先后；比如源码直连的总开关 source_direct=），再是 docs=。
		// 摘要里只报开没开或数值，不回显配置的原值
		fmt.Fprintf(stdout, "配置可用：env=%s listen=%s db=ok loops=%t%s docs=%t（值不回显）\n",
			settings.Env, addr, a.LoopsEnabled(), a.FeatureSummary(app.SummaryCheck), control.DocsEnabled(os.LookupEnv))
		a.Close()
		return 0
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		a.Close()
		fmt.Fprintf(stderr, "ohpcd-scheduler: 监听 %s 失败: %v\n", addr, err)
		return 1
	}
	return serveControl(ctx, a, ln, addr, settings, stderr)
}

// serveControl：在已经拿到的监听上起 HTTP 服务与周期循环，ctx 结束后收摊：先停止接新请求、给在途请求最多 5 秒，
// 再停周期循环、关连接池（同 uvicorn 关停 + lifespan 的顺序）。退出码 0；HTTP 服务自己出错退出（不是 ctx 结束
// 引起的）才是 1。
func serveControl(ctx context.Context, a controlApp, ln net.Listener, addr string, settings *control.Settings, stderr io.Writer) int {
	srv := &http.Server{
		Handler: a.Handler(),
		// 只限「读完请求头」的时间（10 秒）与空闲连接的存活时间（120 秒）。有意不设 ReadTimeout / WriteTimeout
		// （安全加固时核对过）：认领是长轮询（最长 20 秒），看板以后有流式推送，
		// 产物与作业日志的上传、下载速度取决于工位网络，整个请求的读、写时间不能一刀切地设死。请求体的大小
		// 由每条路由的上限管（`ohpcd-kernel/control/api/bodylimit.go`）。
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	a.Start(ctx)
	// 「监听」那一行：内核的几项之后是功能包登记的几项（比如接入层配齐了没有 ingress=、模型网关开没开 llm=）
	fmt.Fprintf(stderr, "ohpcd-scheduler control 监听 %s env=%s loops=%t%s\n",
		addr, settings.Env, a.LoopsEnabled(), a.FeatureSummary(app.SummaryListen))
	// 功能包登记的启动告警（比如配了接入层地址、服务令牌表里却没有回调用的那枚令牌：手动触发入口不可用）。只告警，不拒绝启动
	for _, notice := range a.StartupNotices() {
		slog.Warn(notice)
	}
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := srv.Shutdown(shutdownCtx); err != nil {
			_ = srv.Close()
		}
	}()
	serveErr := srv.Serve(ln)
	a.Close()
	if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
		fmt.Fprintf(stderr, "ohpcd-scheduler: HTTP 服务退出: %v\n", serveErr)
		return 1
	}
	return 0
}

// printConfigError：配置校验没过——每个问题一行，不带任何输入值（ConfigError 的每一条本身就不含值）。
func printConfigError(stderr io.Writer, err error) {
	fmt.Fprintln(stderr, "ohpcd-scheduler: 配置不对：")
	var cfgErr *control.ConfigError
	if errors.As(err, &cfgErr) {
		for _, e := range cfgErr.Errors {
			fmt.Fprintln(stderr, "  - "+e)
		}
		return
	}
	fmt.Fprintln(stderr, "  - "+err.Error())
}

// setLogging：logging.basicConfig 的等价物——根日志器按配置的级别写 w，一行一条「时间 级别 名字: 正文」。
// 级别名照 Python 的写法；认不出来的名字按 INFO（同 getattr(logging, …, logging.INFO) 的缺省）。
func setLogging(level string, w io.Writer) {
	slog.SetDefault(slog.New(newPythonHandler(w, pythonLevel(level))))
}

// pythonLevel：Python 的级别名 → slog 的级别。
func pythonLevel(name string) slog.Level {
	switch strings.ToUpper(name) {
	case "DEBUG":
		return slog.LevelDebug
	case "WARNING", "WARN":
		return slog.LevelWarn
	case "ERROR", "CRITICAL", "FATAL":
		return slog.LevelError
	default: // INFO，以及空串和认不出来的名字
		return slog.LevelInfo
	}
}

// pythonHandler：按 Python logging 的缺省格式写记录——「2026-12-05 10:00:00,123 INFO 名字: 正文 键=值 …」。
// Python 那条记录的名字是日志器的名字（模块路径）；这边没有日志器，用发出这条记录的源文件所在的目录名代替
// （scheduler / api / storage …）。
type pythonHandler struct {
	w     io.Writer
	level slog.Level
	// attrs：With / WithGroup 带上的属性，写在记录自带的属性前面。
	attrs []slog.Attr
	mu    *sync.Mutex // 多个协程同时写同一个 io.Writer
}

func newPythonHandler(w io.Writer, level slog.Level) *pythonHandler {
	return &pythonHandler{w: w, level: level, mu: &sync.Mutex{}}
}

func (h *pythonHandler) Enabled(_ context.Context, l slog.Level) bool { return l >= h.level }

func (h *pythonHandler) Handle(_ context.Context, r slog.Record) error {
	name := "?"
	if r.PC != 0 {
		frame, _ := runtime.CallersFrames([]uintptr{r.PC}).Next()
		name = sourceName(frame.File)
	}
	var b strings.Builder
	fmt.Fprintf(&b, "%s %s %s: %s", r.Time.Format("2006-01-02 15:04:05,000"), pythonLevelName(r.Level), name, r.Message)
	for _, a := range h.attrs {
		fmt.Fprintf(&b, " %s=%v", a.Key, a.Value)
	}
	r.Attrs(func(a slog.Attr) bool {
		fmt.Fprintf(&b, " %s=%v", a.Key, a.Value)
		return true
	})
	b.WriteByte('\n')
	h.mu.Lock()
	defer h.mu.Unlock()
	_, err := io.WriteString(h.w, b.String())
	return err
}

func (h *pythonHandler) WithAttrs(attrs []slog.Attr) slog.Handler {
	clone := *h
	clone.attrs = append(slices.Clip(h.attrs), attrs...)
	return &clone
}

func (h *pythonHandler) WithGroup(string) slog.Handler {
	// 分组只影响结构化输出里属性的名字；这边是一行文本，属性照旧逐条写
	return h
}

// pythonLevelName：slog 的级别 → Python 的级别名（WARNING 不缩写）。
func pythonLevelName(l slog.Level) string {
	switch {
	case l < slog.LevelInfo:
		return "DEBUG"
	case l < slog.LevelWarn:
		return "INFO"
	case l < slog.LevelError:
		return "WARNING"
	}
	return "ERROR"
}

// sourceName：发出记录的源文件所在的目录名（scheduler / api / app …）——当 Python 那边的日志器名用。
// 这个仓库自己的入口代码（entry 目录）没有这样的目录名，记在程序名 ohpcd-scheduler 下。
func sourceName(file string) string {
	dir := path.Dir(file)
	if dir == "entry" || path.Base(dir) == "entry" {
		return "ohpcd-scheduler"
	}
	return path.Base(dir)
}
