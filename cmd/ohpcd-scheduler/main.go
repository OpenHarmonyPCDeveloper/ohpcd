// ohpcd-scheduler：OHPCD 后台服务的程序入口——公开的构建，装的是内核与 CI（子命令、退出码见 entry 包的说明）。
package main

import (
	"os"

	"github.com/OpenHarmonyPCDeveloper/ohpcd/entry"
)

func main() { os.Exit(entry.Run(os.Args[1:], os.Stdout, os.Stderr)) }
