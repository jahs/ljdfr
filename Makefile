# ljdfr checks. `make check` runs everything; each target works alone.
#
# Tools (override on the command line, e.g. `make lint LUACHECK=/path/to/luacheck`):
LUACHECK ?= luacheck
LUALS    ?= lua-language-server
TMP      ?= $(or $(TMPDIR),/tmp)

.PHONY: check test lint typecheck golden install uninstall

check: lint typecheck test

# Core and theme tests under both interpreters: LuaJIT (what runs) and
# Lua 5.5 (what keeps core/ and themes/ portable to a C + Lua host).
# Then the Linux adapters (decode, cache, pixels), LuaJIT only, and the
# golden frames: themes through the app, every step's pixels hashed and
# compared with test/golden/ (re-baseline: make golden).
test:
	luajit test/run.lua
	lua test/run.lua
	luajit test/linux.lua
	luajit test/golden.lua

golden:
	luajit test/golden.lua --update

# Lint each layer against the globals of the runtime it must run on
# (.luacheckrc). --no-default-config: ignore ~/.config/luacheck.
lint:
	$(LUACHECK) --no-default-config --config .luacheckrc . ljdfr

# Check LuaCATS annotations (types/ljdfr.lua, .luarc.json). Exit 1 on
# any warning or error.
typecheck:
	$(LUALS) --check=. --checklevel=Warning --check_format=pretty --logpath=$(TMP)/ljdfr-luals

# Install as root: `sudo make install`. The daemon and its themes go to
# $(PREFIX)/share/ljdfr, owned by root and not writable by the user who
# built them (the code runs as the service), with a symlink in $(BINDIR).
# Only runtime Lua/PNG/doc files are copied; themes/apple (generated, not
# redistributable) is never installed, and no .git directory is required.
PREFIX   ?= /usr/local
DESTDIR  ?=
BINDIR   ?= $(PREFIX)/bin
SHAREDIR  = $(PREFIX)/share/ljdfr
# Vendor directories (both searched for PREFIX=/usr/local and /usr), so
# /etc stays the admin's: `systemctl mask ljdfr` puts its /dev/null link in
# /etc/systemd/system, which a unit installed there would collide with.
UNITDIR  ?= $(PREFIX)/lib/systemd/system
RULESDIR ?= $(PREFIX)/lib/udev/rules.d
RULES     = 72-touchbar-ljdfr-seat.rules 99-zz-touchbar-ljdfr.rules 99-zz-touchbar-ljdfr-mode.rules
RUNTIME   = ljdfr README.md LICENSE THIRD_PARTY_NOTICES.md \
            $(shell find core adapters themes -path 'themes/apple' -prune -o \
              -type f ! -name '.*' \( -name '*.lua' -o -name '*.png' \) -print | sort)

install:
	@test -n "$(RUNTIME)" || { echo "install: no runtime files found" >&2; exit 1; }
	rm -rf '$(DESTDIR)$(SHAREDIR)'
	for f in $(RUNTIME); do install -D -m 0644 "$$f" '$(DESTDIR)$(SHAREDIR)'/"$$f" || exit 1; done
	chmod 0755 '$(DESTDIR)$(SHAREDIR)/ljdfr'
	install -d -m 0755 '$(DESTDIR)$(BINDIR)' '$(DESTDIR)$(UNITDIR)' '$(DESTDIR)$(RULESDIR)'
	ln -sfn '$(SHAREDIR)/ljdfr' '$(DESTDIR)$(BINDIR)/ljdfr'
	sed 's|@PREFIX@|$(PREFIX)|g' etc/systemd/system/ljdfr.service > '$(DESTDIR)$(UNITDIR)/ljdfr.service'
	chmod 0644 '$(DESTDIR)$(UNITDIR)/ljdfr.service'
	for r in $(RULES); do install -m 0644 "etc/udev/rules.d/$$r" '$(DESTDIR)$(RULESDIR)'/"$$r" || exit 1; done
	if [ -z '$(DESTDIR)' ]; then systemctl daemon-reload && udevadm control --reload; fi

uninstall:
	if [ -z '$(DESTDIR)' ]; then systemctl stop ljdfr.service || true; fi
	rm -rf '$(DESTDIR)$(SHAREDIR)'
	rm -f '$(DESTDIR)$(BINDIR)/ljdfr' '$(DESTDIR)$(UNITDIR)/ljdfr.service'
	for r in $(RULES); do rm -f '$(DESTDIR)$(RULESDIR)'/"$$r"; done
	if [ -z '$(DESTDIR)' ]; then systemctl daemon-reload && udevadm control --reload; fi
