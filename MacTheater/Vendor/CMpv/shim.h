/* SPDX-License-Identifier: GPL-3.0-or-later */
/* 模块: M07 · 文件: shim.h · 责任: 使用本机安装的上游头文件 */
#pragma once
#if __has_include(<mpv/client.h>)
#include <mpv/client.h>
#include <mpv/render_gl.h>
#elif __has_include("/opt/homebrew/include/mpv/client.h")
#include "/opt/homebrew/include/mpv/client.h"
#include "/opt/homebrew/include/mpv/render_gl.h"
#elif __has_include("/usr/local/include/mpv/client.h")
#include "/usr/local/include/mpv/client.h"
#include "/usr/local/include/mpv/render_gl.h"
#else
#error "libmpv headers are required; see the M07 local playback handoff."
#endif
