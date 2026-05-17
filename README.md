# jallsyms

![preview](images/preview.png)

JVM 符号映射工具，将正在运行的 HotSpot JVM 中 JIT 编译方法的地址-符号映射
输出为 `perf.map` 格式，用于 Linux `perf` 等性能分析工具。

## 安装

### 前置依赖

- [Zig 0.16.0](https://ziglang.org/download/) 编译器
- libc 头文件
- JDK 头文件（`jni.h`、`jvmti.h`）

### 编译

```bash
# ReleaseFast 模式编译
zig build -Doptimize=ReleaseFast

# 手动指定 JDK 路径
zig build -Doptimize=ReleaseFast -Djdk=/path/to/jdk

# 静态构建（将 agent .so 嵌入 CLI 二进制，单文件部署）
zig build -Doptimize=ReleaseFast -Dstatic
```

### 编译产物

```
zig-out/
├── bin/jallsyms       # CLI 主程序
└── lib/libjallsyms.so # JVMTI agent 动态库（静态模式下嵌入 CLI，不单独生成）
```

## 使用

```bash
# 附加到目标 JVM，输出符号到 stdout
jallsyms -p <PID>

# 输出到文件（供 perf 使用）
jallsyms -p <PID> -o /tmp/perf.map

# 同时解析已加载的本地共享库符号（.so 中的 C/C++ 符号）
jallsyms -p <PID> --enable-native-library -o /tmp/perf.map

# 查看帮助
jallsyms -h
```

环境变量 `JVM_MAP_DUMP_VERBOSE=1` 可开启详细调试日志。

### 输出格式

标准 [perf.map](https://www.kernel.org/doc/html/latest/trace/perf.html) 格式，每行一条记录：

```
<十六进制地址> <十六进制大小> <符号名称>
```

示例：
```
7f3a4b5c0000 3a0 java.util.HashMap::put(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;
7f3a4b5c1000 1e0 java.lang.String::equals(Ljava/lang/Object;)Z
```

| 类型 | 名称格式 | 示例 |
|------|----------|------|
| JIT 编译方法 | `包名.类名::方法名(参数类型)返回值类型` | `java.util.HashMap::put(...)` |
| JVM 动态生成代码 | JVM 提供的原始名称 | `Unsafe_SetMemory` |
| 本地共享库符号 (C/C++) | demangled 符号名 | `std::vector::push_back` |

## 说明

`jallsyms` 通过 JVMTI agent 附加到目标 JVM 进程，收集 JIT 编译方法的地址和符号信息，输出为 `perf.map` 格式，可与 Linux `perf`、FlameGraph 等工具配合使用进行性能分析。

- 支持 **JIT 编译方法** 和 **JVM 动态生成代码** 的符号解析
- 可选开启 **本地共享库符号** 解析（`--enable-native-library`）
- 支持 **静态构建** 模式，单文件部署无需额外 agent 库
- 自动检测目标进程是否为 JVM 进程

## 头文件自定义

### JDK 头文件查找顺序

`build.zig` 按以下顺序查找 `jvmti.h`：

1. **本地 `include/<os>_<arch>/` 目录** — 存在则直接使用
2. **`JAVA_HOME`** 环境变量
3. **`-Djdk=`** 构建选项
4. **`/usr/lib/jvm/`** 下的 JDK 目录（Linux）

### 添加新平台的头文件

在 `include/` 下创建 `<os>_<arch>/` 目录，放入对应的 `jni.h` 和 `jvmti.h`：

```
include/
├── linux_x86_64/
│   ├── jni.h
│   └── jvmti.h
└── darwin_aarch64/
    ├── jni.h
    └── jvmti.h
```

> `include/linux_x86_64/` 已预置了 JDK 头文件，Linux x86_64 上编译无需额外配置。
> 其他平台/架构需自行设置 `JAVA_HOME` 或 `-Djdk`，或在 `include/` 下创建对应目录放置头文件。

