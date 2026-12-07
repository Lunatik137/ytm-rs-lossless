# Translating

UI strings live in Fluent (`.ftl`) catalogs under [`locales/`](locales/), one folder per language (`locales/en-US/` is the source of truth).

## Adding or Updating Translations

1. Open the target locale folder (for example [`locales/vi-VN/`](locales/vi-VN/) or [`locales/en-US/`](locales/en-US/)).
2. Keep every message key (before `=`) and `{ $placeholder }` variable intact.
3. Validate Fluent key parity and syntax:

```powershell
cargo test i18n
```

For general upstream translation guidelines, see [`grapedjuice/ytm-rs`](https://github.com/grapedjuice/ytm-rs/blob/main/TRANSLATING.md).
