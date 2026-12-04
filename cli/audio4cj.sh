#!/bin/sh
# audio4cj CLI 启动器：cjpm 的 executable 产物固定命名 main，
# 这里把它包装成用户友好的命令名。
exec "$(dirname "$0")/target/release/bin/main" "$@"
