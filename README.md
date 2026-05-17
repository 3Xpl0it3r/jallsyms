# jallsyms

JVM 符号映射工具，将正在运行的 HotSpot JVM 中 JIT 编译方法的地址-符号映射
输出为 `perf.map` 格式，用于 Linux `perf`等其他perf工具性能分析。

## 编译安装

前置依赖：[Zig 0.16.0](https://ziglang.org/download/) 编译器、libc 头文件、JDK 头文件（`jni.h`、`jvmti.h`）。

### JDK 头文件查找逻辑

`build.zig` 按以下顺序寻找 `jvmti.h`：

1. **本地 `include/<os>_<arch>/` 目录**（如 `include/linux_x86_64/`、`include/darwin_aarch64/`）—— 存在则直接使用
2. **`JAVA_HOME`** 环境变量指向的 JDK
3. **`-Djdk=`** 构建选项指定路径
4. **`/usr/lib/jvm/`** 下的 JDK 目录（Linux）

> 注意：`include/` 下已预置了 `include/linux_x86_64/` 的 JDK 头文件，在 Linux x86_64 上编译时无需额外配置 JDK。
> 其他平台/架构需要自行设置 `JAVA_HOME` 或 `-Djdk` 指向 JDK 安装路径。

```bash
# 编译（ReleaseFast 模式）
zig build -Doptimize=ReleaseFast

# 如果 zig 找不到 JDK 头文件，手动指定 JDK 路径
zig build -Doptimize=ReleaseFast -Djdk=/path/to/jdk

# 静态构建（将 agent .so 嵌入 CLI 二进制，单文件部署）
zig build -Doptimize=ReleaseFast -Dstatic
```

编译产物在 `zig-out/`：
- `zig-out/bin/jallsyms` — CLI 主程序
- `zig-out/lib/libjallsyms.so` — JVMTI agent 动态库（静态模式下被嵌入，不单独生成）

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

## 输出格式

输出为标准的 [perf.map](https://www.kernel.org/doc/html/latest/trace/perf.html) 格式，每行一条符号记录：

```
<十六进制地址> <十六进制大小> <符号名称>
```

例如：
```
7f3a4b5c0000 3a0 java.util.HashMap::put(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;
7f3a4b5c1000 1e0 java.lang.String::equals(Ljava/lang/Object;)Z
```

### 符号名称格式

| 类型 | 名称格式 | 示例 |
|------|----------|------|
| JIT 编译方法 | `包名.类名::方法名(参数类型)返回值类型` | `java.util.HashMap::put(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;` |
| JVM 动态生成代码 | JVM 提供的原始名称 | `Unsafe_SetMemory` |
| 本地共享库符号 (C/C++) | demangled 符号名 | `std::vector::push_back` |

