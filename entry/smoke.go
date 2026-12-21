package entry

// 冒烟子命令（smoke）：对着一套跑着的控制面 / 接入层做端到端检查的四个小工具，不启动任何服务。实现在
// internal/livesmoke，这里只管参数。
//
//	ohpcd-scheduler smoke control   控制面冒烟：33 个场景
//	ohpcd-scheduler smoke ingress   接入层冒烟：43 项核对
//	ohpcd-scheduler smoke simulate  送一个事件进控制面并等它跑完，结论按 JSON 输出
//	ohpcd-scheduler smoke token     签一枚管理员令牌；令牌只写标准输出
//
// 参数写错（缺必填项、数字写错、选项不认识）是退出码 2。
// 各命令的说明见 docs/smoke.md。

import (
	"flag"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	"github.com/OpenHarmonyPCDeveloper/ohpcd/livesmoke"
)

const (
	// defaultSmokeControlURL / defaultSmokeIngressURL：两个冒烟命令不给地址时的缺省值，与两个服务不给设置时的
	// 监听地址相同（都只监听回环地址）。服务监听在别的地址时要带 --base-url / --url。
	defaultSmokeControlURL = "http://127.0.0.1:8091"
	defaultSmokeIngressURL = "http://127.0.0.1:8092"
	// defaultIngressEnvFile / defaultSecretsEnv：接入层的 env 文件（标准布局，与 control.env、verifier.env 同目录）
	// 与门户的密钥文件。
	defaultIngressEnvFile = "/etc/ohpcd-scheduler/ingress.env"
	defaultSecretsEnv     = "/etc/ohpcd/secrets.env"
	// smokeControlBaseURLEnv：--base-url 不给时 control / simulate 两个命令取地址的环境变量。
	smokeControlBaseURLEnv = "OHPCD_CONTROL_BASE_URL"
)

// runSmoke：冒烟子命令。不认识命令、后面什么都没跟：用法打到 stderr，退出码 2。
func runSmoke(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "ohpcd-scheduler: smoke 后面要跟一个命令")
		smokeUsage(stderr)
		return 2
	}
	switch args[0] {
	case "control":
		return runSmokeControl(args[1:], stdout, stderr)
	case "ingress":
		return runSmokeIngress(args[1:], stdout, stderr)
	case "simulate":
		return runSmokeSimulate(args[1:], stdout, stderr)
	case "token":
		return runSmokeToken(args[1:], stdout, stderr)
	}
	fmt.Fprintf(stderr, "ohpcd-scheduler: 不认识的冒烟命令 %q\n", args[0])
	smokeUsage(stderr)
	return 2
}

func smokeUsage(w io.Writer) {
	fmt.Fprint(w, `用法：ohpcd-scheduler smoke <命令> [选项]

  control   控制面冒烟：建 run、等工位执行、核对结果，共 33 个场景
  ingress   接入层冒烟：模拟 AtomGit 事件，核对验签到回写的整条链，共 43 项
  simulate  送一个事件进控制面并等它跑完，结论按 JSON 输出
  token     用门户的密钥文件签一枚管理员令牌，令牌只写标准输出

各命令的选项：ohpcd-scheduler smoke <命令> -h
`)
}

// newSmokeFlags：一个冒烟命令的参数集。用法文字统一成「用法：ohpcd-scheduler smoke <命令> [选项]」。
func newSmokeFlags(name string, stderr io.Writer) *flag.FlagSet {
	fs := flag.NewFlagSet("smoke "+name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	fs.Usage = func() {
		fmt.Fprintf(stderr, "用法：ohpcd-scheduler smoke %s [选项]\n", name)
		fs.PrintDefaults()
	}
	return fs
}

// parseSmokeFlags：解析参数。写错了（选项不认识、数字格式不对）由 flag 包把原因和用法打到 stderr；多出来的参数
// 也是用法错。两种情况都返回 false，调用方给退出码 2。
func parseSmokeFlags(fs *flag.FlagSet, args []string, stderr io.Writer) bool {
	if err := fs.Parse(args); err != nil {
		return false
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 多出来的参数 %q\n", fs.Arg(0))
		fs.Usage()
		return false
	}
	return true
}

// flagGiven：这个选项在命令行上有没有出现（与「没出现、取缺省值」区分开）。
func flagGiven(fs *flag.FlagSet, name string) bool {
	given := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == name {
			given = true
		}
	})
	return given
}

// usageFault：参数的值不合法——一句话加用法，退出码 2。
func usageFault(fs *flag.FlagSet, stderr io.Writer, format string, args ...any) int {
	fmt.Fprintf(stderr, "ohpcd-scheduler: "+format+"\n", args...)
	fs.Usage()
	return 2
}

// smokeControlURL：--base-url 不给时 control / simulate 用的控制面地址——环境变量 OHPCD_CONTROL_BASE_URL，
// 再没有就是本机 8091。
func smokeControlURL() string {
	if v := os.Getenv(smokeControlBaseURLEnv); v != "" {
		return v
	}
	return defaultSmokeControlURL
}

// applySmokeEnvFile：--env-file——把一个 KEY=VALUE 文件读进进程的环境变量（进程里已有的键不覆盖）。读不了、
// 解析不了：一句话，退出码 2。
func applySmokeEnvFile(path string, stderr io.Writer) int {
	env, err := livesmoke.LoadEnvFile(path)
	if err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 读不了环境变量文件：%v\n", err)
		return 2
	}
	if err := livesmoke.ApplyEnvFile(env, os.LookupEnv, os.Setenv); err != nil {
		fmt.Fprintf(stderr, "ohpcd-scheduler: 设置环境变量失败：%v\n", err)
		return 2
	}
	return 0
}

// runSmokeControl：控制面冒烟。服务令牌取环境变量 OHPCD_CONTROL_SERVICE_TOKENS 的第一项。
// 退出码：0 全部通过；1 有场景没通过、点名的场景不存在、服务令牌取不到；2 参数错、--env-file 读不了。
func runSmokeControl(args []string, stdout, stderr io.Writer) int {
	fs := newSmokeFlags("control", stderr)
	baseURL := fs.String("base-url", "", "控制面地址；不给就用环境变量 "+smokeControlBaseURLEnv+"，再没有就是 "+defaultSmokeControlURL)
	envFile := fs.String("env-file", "", "先把这个 KEY=VALUE 文件读进环境变量（进程里已有的键不覆盖）；部署环境里控制面的 env 文件就是这种格式")
	only := fs.String("only", "", "只跑点名的场景（逗号分隔）")
	wait := fs.Int("wait", 180, "单个 run 最多等多少秒")
	verbose := fs.Bool("verbose", false, "通过的场景也打印完整的核对报告")
	if !parseSmokeFlags(fs, args, stderr) {
		return 2
	}
	if *envFile != "" {
		if code := applySmokeEnvFile(*envFile, stderr); code != 0 {
			return code
		}
	}
	if !flagGiven(fs, "base-url") {
		*baseURL = smokeControlURL()
	}
	return livesmoke.RunControl(livesmoke.ControlOptions{
		BaseURL: *baseURL, Only: *only, Wait: *wait, Verbose: *verbose,
	}, stdout, stderr)
}

// runSmokeIngress：接入层冒烟（原接入层的冒烟脚本）。
// 退出码：0 全部通过；1 有核对没通过或脚本中途出错；2 参数错，或 env 文件里缺 webhook 密钥、控制面令牌。
func runSmokeIngress(args []string, stdout, stderr io.Writer) int {
	fs := newSmokeFlags("ingress", stderr)
	envFile := fs.String("env", defaultIngressEnvFile, "接入层的 env 文件（KEY=VALUE）")
	url := fs.String("url", defaultSmokeIngressURL, "接入层地址")
	timeout := fs.Float64("timeout", 300, "每一项核对最多等多少秒")
	if !parseSmokeFlags(fs, args, stderr) {
		return 2
	}
	return livesmoke.RunIngress(livesmoke.IngressOptions{EnvFile: *envFile, URL: *url, Timeout: *timeout}, stdout, stderr)
}

// runSmokeSimulate：送一个事件进控制面并等它跑完。
// 退出码：0 run 收尾且结论是 success；1 结论不是 success、停在 action_required、服务令牌取不到、脚本出错；
// 2 参数错或等待超时（脚本本身也是这样分的）。
func runSmokeSimulate(args []string, stdout, stderr io.Writer) int {
	fs := newSmokeFlags("simulate", stderr)
	baseURL := fs.String("base-url", "", "控制面地址；不给就用环境变量 "+smokeControlBaseURLEnv+"，再没有就是 "+defaultSmokeControlURL)
	event := fs.String("event", "push", "事件类型：push、pr、dispatch")
	workflow := fs.String("workflow", "", "workflow YAML 文件（必填）")
	path := fs.String("path", ".github/workflows/ci.yml", "workflow 在仓库里的路径")
	repo := fs.String("repo", "atomgit/ohpcd/smoke", "provider/owner/name")
	delivery := fs.String("delivery", "", "投递 id（幂等键的一部分）；不给就每次新生成")
	wait := fs.Int("wait", 180, "最多等多少秒")
	approve := fs.Bool("approve", false, "停在 action_required 时自动放行")
	cancelAfter := fs.String("cancel-after", "", "建 run 后过这么多秒取消它（秒，可以带小数）")
	poll := fs.Float64("poll", 1, "轮询间隔（秒）")
	if !parseSmokeFlags(fs, args, stderr) {
		return 2
	}
	// 事件类型与必填项在解析参数时就拦下，退出码 2
	switch *event {
	case "push", "pr", "dispatch":
	default:
		return usageFault(fs, stderr, "--event 只能是 push、pr、dispatch 中的一个，得到 %q", *event)
	}
	if *workflow == "" {
		return usageFault(fs, stderr, "必须给 --workflow")
	}
	var cancel *float64
	if *cancelAfter != "" {
		seconds, err := strconv.ParseFloat(strings.TrimSpace(*cancelAfter), 64)
		if err != nil {
			return usageFault(fs, stderr, "--cancel-after 要写成一个数字（秒），得到 %q", *cancelAfter)
		}
		cancel = &seconds
	}
	if !flagGiven(fs, "base-url") {
		*baseURL = smokeControlURL()
	}
	return livesmoke.RunSimulate(livesmoke.SimulateOptions{
		BaseURL: *baseURL, Event: *event, Workflow: *workflow, Path: *path, Repo: *repo, Delivery: *delivery,
		Wait: *wait, Approve: *approve, CancelAfter: cancel, Poll: *poll,
	}, stdout, stderr)
}

// runSmokeToken：签一枚管理员门户令牌（有效期写死 1 小时）。密钥只用来签名，
// 任何输出里都不出现；令牌只写标准输出。退出码：0；1 密钥文件读不了或缺键；2 参数错。
func runSmokeToken(args []string, stdout, stderr io.Writer) int {
	fs := newSmokeFlags("token", stderr)
	envFile := fs.String("env", defaultSecretsEnv, "门户的密钥文件（KEY=VALUE；从中取 JWT_SECRET 与 ADMIN_GITCODE_LOGINS）")
	minutes := fs.Int("minutes", 60, "令牌有效期（分钟）")
	if !parseSmokeFlags(fs, args, stderr) {
		return 2
	}
	if *minutes < 1 {
		return usageFault(fs, stderr, "--minutes 至少是 1")
	}
	return livesmoke.RunToken(livesmoke.TokenOptions{EnvFile: *envFile, Minutes: *minutes}, stdout, stderr)
}
