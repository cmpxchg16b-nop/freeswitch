# Debian 13 多阶段交叉构建 Dockerfile：问题与验收记录

日期：2026-12-17（Asia/Shanghai）
分支：`feature/debian13-multiplatform-dockerfile`
目标镜像：`registry.tiancha.me/freeswitch:12171755`

## 1. 任务与最终结果

本次以 `docker/examples/Debian11/Dockerfile` 为参考，将原来在单个 Debian 11 容器中直接克隆、编译并安装 FreeSWITCH 的方式，改造成 Debian 13（trixie）三阶段、可复现的 deb 打包与交付流程。

新增文件：

- `Dockerfile`：完整三阶段交叉构建、deb 打包、安装及运行定义。
- `.dockerignore`：排除 `.git`、临时调研目录及容器配方，减少构建上下文并避免无关改动触发重编译。

三个阶段如下：

| 阶段 | 执行平台 | 主要职责 |
|---|---|---|
| `dependency-packages` | 始终为 `BUILDPLATFORM` | 下载固定版本的 libks、sofia-sip、spandsp、signalwire-c，使用原生交叉工具链生成目标架构依赖 deb。 |
| `freeswitch-package` | 始终为 `BUILDPLATFORM` | 编译当前 FreeSWITCH 源码，`make install DESTDIR=/pkgroot` 暂存安装，生成 FreeSWITCH deb 并汇总运行时包。 |
| `runtime` | 始终为 `TARGETPLATFORM` | 通过 apt 安装 FreeSWITCH、libks2、libsofia-sip-ua0、libspandsp4、signalwire-client-c2 及其 Debian 依赖，建立非 root 运行环境。 |

最终支持：

- `linux/amd64`
- `linux/arm64`

交付镜像使用 `debian:trixie-slim`，默认启用 Debian 11 示例的模块集并额外启用 `mod_shout`。镜像包含非 root `freeswitch` 用户、前台启动命令、健康检查和常用 SIP/ESL/WebRTC 端口，不包含编译器、源码树、开发包、调试包、临时 deb 或 apt 索引缓存。

## 2. 构建与验收环境

- 构建主机架构：`aarch64` / `linux/arm64`
- Docker client/server：29.8.0
- BuildKit：v0.33.0
- 可用资源：6 CPU、约 8 GiB 内存
- 主要交叉路径：`linux/arm64` 构建平台生成 `linux/amd64` 产物
- 对照路径：`linux/arm64` 构建平台生成 `linux/arm64` 产物

初次直接运行 amd64 Debian 容器时返回：

```text
exec /usr/bin/uname: exec format error
```

通过以下命令仅为**交付安装和运行验收**补充 amd64 binfmt/QEMU 支持：

```bash
docker run --rm --privileged tonistiigi/binfmt --install amd64
```

前两个构建阶段仍固定为 `BUILDPLATFORM`，由原生 arm64 的 `x86_64-linux-gnu-gcc/g++` 生成 amd64 对象，没有退回到“用 QEMU 编译整个 amd64 构建环境”的方式。

## 3. 下载及依赖打包阶段的问题

### 3.1 Debian 13 与当前源码的依赖名称、版本不一致

**现象**

Debian 11 示例中的若干包已更名或不再适用于当前 FreeSWITCH：

- `libtiff5-dev` 应调整为 `libtiff-dev`。
- 当前 configure 查找 Lua 5.3/5.2/5.1，而不是 Lua 5.4，因此使用 `liblua5.3-dev`。
- Debian 13 不再提供旧示例中的 `libavresample-dev`，FFmpeg 构建改用 `libswresample-dev`。
- 当前 `configure.ac` 强制要求 `spandsp >= 3.1.1` 和 `sofia-sip-ua >= 1.13.20`。

**处理**

按当前 configure 的实际检查更新开发包，并固定以下上游提交，避免浮动 master 导致结果不可复现：

| 依赖 | 固定提交 | 本次版本 |
|---|---|---|
| libks | `8fecef159cad2d0bd4630fec15179c9dd28b4be7` | 2.1.0 |
| sofia-sip | `22a2c2a3cb7221324ac9faa91bbd885bdb86495c` | 1.13.20 |
| spandsp | `51c5f417b1a9b9375a1b9c53ad7b78180de37611` | 3.1.1 |
| signalwire-c | `6143976e8c8c78ad716bee777d1c7ed9bb8c1b0c` | 2.0.7 |

SpanDSP 旧 `packages` 分支曾是 3.0.0，不能满足当前源码要求；本次使用包含 3.1.1 的已验证提交。

### 3.2 CPack 把目标 deb 错标为构建机架构

**现象**

libks 和 signalwire-c 的 CMakeLists 会执行 `dpkg --print-architecture` 并无条件覆盖 `CPACK_DEBIAN_PACKAGE_ARCHITECTURE`。在 arm64 构建 amd64 时，仅设置 `CMAKE_SYSTEM_PROCESSOR` 或普通 CPack 参数，仍可能把包标记为 arm64。

**处理**

在构建阶段创建 `dpkg-target` 包装器：处理 `--print-architecture` 时返回 `TARGETARCH`，其他参数继续交给真实 `/usr/bin/dpkg`。CMake 通过以下参数使用该包装器：

```text
-DDPKG_CMD=/usr/local/bin/dpkg-target
```

依赖阶段结束后逐个读取 deb 的 `Architecture`，只要不是 `TARGETARCH`（或允许的 `all`）就立即失败，避免错误架构进入交付阶段。

### 3.3 libks 的 CPack changelog 在源码目录外配置时失败

**现象**

第一次采用 `cmake -S libks -B libks/build` 时，CPack 的 Git changelog 逻辑在错误工作目录执行，出现：

```text
fatal: not a git repository
string sub-command REPLACE requires at least four arguments
```

修正 Git 工作目录后，又进一步出现：

```text
file INSTALL cannot find "libks/build/changelog.Debian.gz"
```

**处理**

上游对 changelog 的写入、gzip 和安装路径均假定“源码目录内构建”。最终遵循其打包脚本的方式，在 libks 和 signalwire-c 源码目录内执行 `cmake .`，并使用完整 Git 克隆保留标签和历史。没有再为每一个相对路径单独增加脆弱补丁。

### 3.4 Sofia-SIP 的手写 configure 不支持交叉，安装清单又假设非 multiarch 路径

**现象**

上游 `debian/rules` 直接调用 `./configure`，没有传递 `--build/--host`。改用 `dh_auto_configure` 后，库正确安装到 `usr/lib/<triplet>/`，但旧的 `.install` 文件仍查找 `usr/lib/`，导致：

```text
dh_install: warning: Cannot find (any matches for) "usr/lib/libsofia-sip-ua.so.*"
dh_install: error: missing files, aborting
```

**处理**

- 将手写 `./configure` 改为 `dh_auto_configure --`，使 Debian 交叉参数正确传入。
- 将 Sofia 的 `debian/*.install` 中 `usr/lib/` 调整为 `usr/lib/*/`，匹配 multiarch 安装路径。

随后 Sofia 1.13.20 的运行库、开发库、glib 和工具包均成功生成目标架构 deb。

### 3.5 SpanDSP 头文件使用了构建机 triplet

**现象**

上游规则使用 `DEB_BUILD_MULTIARCH` 放置 `spandsp.h`。交叉时即使 deb 能生成，头文件也可能位于构建机目录，目标编译器无法正确使用。

**处理**

在下载副本中将其改为 `DEB_HOST_MULTIARCH`，并在 FreeSWITCH 编译环境中增加：

```text
CPPFLAGS=-I/usr/include/${DEB_HOST_MULTIARCH}
```

### 3.6 SpanDSP 原生代码生成器缺少构建机头文件

**现象**

SpanDSP 在构建期间需要原生运行 `make_v34_probe_signals` 等生成器。它们由原生 `gcc` 编译，但包含 `spandsp.h`，只安装目标架构 TIFF 开发包时会报：

```text
fatal error: tiffio.h: No such file or directory
```

**处理**

在 SpanDSP 阶段额外安装原生 `libjpeg-dev` 和 `libtiff-dev`。生成器继续使用构建机原生头文件和可执行文件，目标 SpanDSP 库仍由目标交叉编译器生成，二者没有混用。

## 4. FreeSWITCH 配置、编译与 deb 打包的问题

### 4.1 `libtpl-dev:amd64` 不存在

**现象**

目标开发包安装阶段出现：

```text
E: Unable to locate package libtpl-dev:amd64
```

**处理**

当前 configure 对 libtpl 的检查是可选的，且默认模块集不依赖它，因此从安装列表删除 `libtpl-dev`，没有用 `-d` 或忽略包管理错误来掩盖其他依赖问题。

### 4.2 Autoconf 无法在交叉环境检查设备文件

**现象**

```text
checking for /dev/ptmx... configure: error: cannot check for file existence when cross compiling
```

APR 随后还会检查 `/dev/zero` 及多项只能运行时探测的能力。

**处理**

增加 `/etc/cross-config.site`，并通过 `CONFIG_SITE` 传给 FreeSWITCH 和 APR 子配置。为两个目标平台都属于 Linux/glibc 的能力提供明确值，包括：

```text
ac_cv_file__dev_ptmx=yes
ac_cv_file__dev_zero=yes
ac_cv_func_sem_open=yes
apr_cv_epoll=yes
apr_cv_process_shared_works=yes
apr_cv_mutex_robust_shared=no
apr_cv_tcp_nodelay_with_cork=yes
apr_cv_mutex_recursive=yes
```

其中 robust mutex 保守关闭，其余值避免无意义的功能禁用或配置中止。

同时显式指定 `--libdir=/usr/lib`，避免 x86_64 的自动探测把安装目录带到 `lib64`。

### 4.3 debhelper 默认兼容级别过旧

**现象**

首次使用自建最小 Debian 元数据打包时：

```text
dh_shlibdeps: error: Compatibility levels before 7 are no longer supported (level 1 requested)
```

**处理**

将构建依赖改为：

```text
Build-Depends: debhelper-compat (= 13)
```

随后 `dh_shlibdeps` 能根据目标 multiarch sysroot 自动生成完整运行时依赖，最终 apt 安装不再需要手工维护一长串库名称。

### 4.4 conffiles 重复写入

**现象**

打包日志中大量出现：

```text
dpkg-deb: warning: conffile name '/etc/freeswitch/...' is duplicated
```

**处理**

避免 `dh_installdeb` 与手工流程重复写入，仅在包内 `DEBIAN/conffiles` 写一次。最终构建不再出现重复 conffile 警告，配置仍按 Debian conffile 管理。

### 4.5 交付阶段缺少运行目录

**现象**

本地 deb 已全部安装成功，但创建非 root 用户后：

```text
chown: cannot access '/var/cache/freeswitch': No such file or directory
```

**处理**

在调整所有者之前显式创建：

```text
/var/cache/freeswitch
/var/log/freeswitch
/var/run/freeswitch
```

## 5. 试运行与诊断过程中的问题

### 5.1 最终镜像没有 `file` 命令

**现象**

静态验收脚本在交付镜像中调用 `file` 时返回 `command not found`。

**处理**

没有为了测试而扩大交付镜像。改用 `docker create`/`docker cp` 将主程序、核心库和模块复制到宿主机，再由宿主机 `file` 检查 ELF 类型。

### 5.2 中间依赖镜像不能直接按名称当作原生镜像运行

**现象**

针对 `--target dependency-packages` 输出的 `freeswitch-deps:amd64` 尝试显式以 `linux/arm64` 运行时，Docker 按标签/清单解析平台并尝试重新拉取。

**处理**

不把该中间产物误当作可运行的原生环境。交叉证据改由以下更可靠的信息确认：构建日志中的 `BUILDPLATFORM`/`uname`、编译器三元组、deb `Architecture`、最终 ELF，以及最终目标镜像的实际运行结果。

### 5.3 验收脚本误报“模块已加载”

**现象**

`fs_cli -x 'load mod_sofia'` 返回 `-ERR [Module already loaded]`，初版脚本把它当作加载失败。

**处理**

将“已加载”单独视为合法状态，并进一步用：

```text
fs_cli -x 'module_exists <module>'
```

确认返回 `true`，避免把幂等加载的正常输出误报为故障。

### 5.4 amd64 在核心初始化时主动 SIGABRT

**现象**

最初生成的 amd64 镜像可以通过构建和 `freeswitch -version`，但启动时在 ESL 监听前出现：

```text
qemu: uncaught target signal 6 (Aborted) - core dumped
```

普通优先级、root 用户以及 `--privileged` 均出现同样问题，因此不是简单的非 root 调度权限或容器 capability 问题。

**排查 DSH 权限的专门对照**

- DSH 母进程为 root。
- `/proc/1/status` 和 DSH 进程状态中的 `CapEff`/`CapBnd` 为全量能力。
- `Seccomp: 0`，没有 seccomp 过滤器。
- 即便如此，使用 `--privileged` 的 amd64 容器仍在同一点中止。
- 相同 Dockerfile 生成的原生 arm64 镜像能够进入 `FreeSWITCH is ready`。

这些结果排除了“DSH 母进程权限不足”这一假设。

**QEMU gdbstub 定位**

目标容器内直接运行 gdb 时，QEMU 的 `ptrace` 返回 `Function not implemented`。改用 `QEMU_GDB=1234` 启动 gdbstub，再由原生 arm64 的 `gdb-multiarch` 远程连接。补齐 libc、动态加载器和 libfreeswitch 的 sysroot 后得到有效回溯：

```text
abort()
switch_core_memory_init() at src/switch_core_memory.c:703
switch_core_init()
switch_core_init_and_modload()
main()
```

进一步逐行检查确认：

1. `fspr_allocator_create()` 第二次调用成功，不是内存不足。
2. pool 创建成功。
3. `fspr_thread_mutex_create(..., APR_THREAD_MUTEX_NESTED, ...)` 返回 `APR_ENOTIMPL`。
4. 根因是交叉配置默认 `apr_cv_mutex_recursive=no`，使 APR 在 `locks/unix/thread_mutex.c` 直接拒绝嵌套 mutex。

**解决**

在 `/etc/cross-config.site` 中加入：

```text
apr_cv_mutex_recursive=yes
```

重建后 amd64 不再中止，容器进入 healthy，ESL 返回 `FreeSWITCH is ready`，关键模块全部加载成功。

### 5.5 非阻断的运行日志：缺少音频资源目录

原生 arm64 模块验收时，`mod_local_stream` 输出：

```text
Can't open directory: /usr/share/freeswitch/sounds/music/8000
```

本次执行的是 `make install`，没有额外下载 `sounds-install`/`moh-install` 音频包，因此该提示与当前交付内容一致，不影响 FreeSWITCH、SIP、ESL 或本次模块加载验收。若后续需要音乐保持和完整语音提示，应在构建打包阶段增加相应音频资源安装与下载缓存，而不是把它误判为交叉编译失败。

## 6. 最终验收证据

### 6.1 构建检查

两个平台均执行：

```bash
docker buildx build --check --platform linux/amd64 .
docker buildx build --check --platform linux/arm64 .
```

结果均为：

```text
Check complete, no warnings found.
```

分别完成完整镜像构建：

```bash
docker buildx build --platform linux/amd64 --build-arg JOBS=6 --load -t freeswitch:amd64 .
docker buildx build --platform linux/arm64 --build-arg JOBS=6 --load -t freeswitch:arm64 .
```

### 6.2 架构、deb 和交付内容

- amd64 的主程序、`libfreeswitch.so`、`mod_sofia.so`、`mod_signalwire.so` 均为 x86-64 ELF。
- arm64 对应文件均为 ARM aarch64 ELF。
- 所有模块执行 `ldd`，没有出现 `not found`。
- 两个镜像均显示 `FreeSWITCH version: 1.11.6-dev~64bit`。
- 包版本如下：

| 包 | 版本 |
|---|---|
| freeswitch | 1.11.6-dev-1docker |
| libks2 | 2.1.0-1~trixie |
| libsofia-sip-ua0 | 1.13.20-0 |
| libspandsp4 | 3.1.1-0 |
| signalwire-client-c2 | 2.0.7-1~trixie |

- 最终镜像以 `freeswitch` 非 root 用户运行。
- `/usr/bin/gcc`、`/usr/src/freeswitch`、`/tmp/freeswitch-packages` 均不存在。

### 6.3 真实启动与模块验收

amd64 和 arm64 均达到 `healthy`，`fs_cli -x status` 均包含：

```text
FreeSWITCH (Version 1.11.6-dev 64bit) is ready
```

以下模块在两个平台上均加载成功，且 `module_exists` 返回 `true`：

- `mod_sofia`
- `mod_verto`
- `mod_shout`
- `mod_spandsp`
- `mod_signalwire`
- `mod_av`
- `mod_sndfile`
- `mod_lua`
- `mod_conference`

容器正常停止，测试容器和诊断临时文件均已清理。

## 7. 多平台清单构建、推送与核验

本次多平台交付使用同一构建上下文和同一份 Dockerfile：

```bash
docker buildx build \
  --platform linux/amd64,linux/arm64 \
  --tag registry.tiancha.me/freeswitch:12171755 \
  --push .
```

推送后通过以下方式核验远端 manifest 包含两个目标平台，而不是两个互相覆盖的单架构标签：

```bash
docker buildx imagetools inspect registry.tiancha.me/freeswitch:12171755
```

如需按当前主机架构运行：

```bash
docker run --rm registry.tiancha.me/freeswitch:12171755 -version
```

在 arm64 主机上显式运行 amd64 交付镜像时，仍需要目标运行环境提供 binfmt/QEMU；这与前两个阶段使用原生交叉工具链并不矛盾。
