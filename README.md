# Evidence

Tests behind the updates on openclaw/openclaw issues 164965, 192088, 204633 and 223804 (2026-12-29).

They use published packages and an unmodified checkout of openclaw at `cd8a4d1cf9`. No phone calls are made. Apart from the package downloads, the only outside request goes to OpenAI's realtime endpoint, with an invalid key.

The jobs named "(expected to fail)" show what happens with `@trycua/cua-driver` 0.84.1.
