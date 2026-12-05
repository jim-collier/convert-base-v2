//	Copyright © 2026 Jim Collier [ID: 2უNაɘ«҂թȹɤξπ๙¿ձϖ]
//	Licensed under the GNU General Public License v2.0 or later. Full text at:
//		https://spdx.org/licenses/GPL-2.0-or-later.html
//	SPDX-License-Identifier: GPL-2.0-or-later

package main

import (
	"strings"
	"time"

	"github.com/jim-collier/convert-base-v2/lib/internal/kit/buildinfo"
)

// buildEpoch is the source commit's time in unix seconds, set at build time with
// -ldflags "-X main.buildEpoch=...". It must stay a var, like version. Empty on a
// plain 'go build' or 'go install', which then prints no build number rather than
// one made up from the clock.
var buildEpoch = ""

// isRelease says whether v is a bare tag like v3.0.0 or v3.0.1-beta1. Anything
// describe adds after one (-3-gabc1234, -dirty), a bare hash, or "dev" is not.
// No regexp, since nothing else links it in.
func isRelease(v string) bool {
	core, pre, _ := strings.Cut(strings.TrimPrefix(v, "v"), "-")
	if len(core) == len(v) || strings.Count(core, ".") != 2 {
		return false
	}
	for _, part := range strings.Split(core, ".") {
		if part == "" || strings.Trim(part, "0123456789") != "" {
			return false
		}
	}
	if pre == "" {
		return true
	}
	for _, tag := range []string{"alpha", "beta", "rc"} {
		if n, ok := strings.CutPrefix(pre, tag); ok {
			return strings.Trim(n, "0123456789") == ""
		}
	}
	return false
}

// versionText is the version line, "convert-base-v2 v3.0.0 build dbrk8", minus
// the build part when nothing stamped one. A non-release build adds the commit
// date, in the viewer's own time zone: "... build dbrk8 (2026-10-23)".
func versionText() string {
	// Build number math is shared now.
	t, ok := buildinfo.Epoch(buildEpoch)
	return buildinfo.Text("convert-base-v2", version, t, ok, isRelease(version), time.Local)
}
