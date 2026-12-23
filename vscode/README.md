# OpenCode Unlimited — VS Code

Статус-бар + палитра для tor-режима opencode-unlimited (только opencode.ai через тор).

## Сборка и установка

```bash
cd vscode
npx --yes @vscode/vsce package --allow-missing-repository
code --install-extension opencode-unlimited-vscode-1.1.0.vsix
```

Или в VS Code: Developer: Install from VSIX…

## Использование

- Иконка слева внизу: `tor: off` / `TOR: on <exit IP>` / `tor: broken` — клик → меню.
- Ctrl+Shift+P → `OpenCode Unlimited: Tor On|Off|Rotate|Status`.
- Вывод команд: View → Output → «OpenCode Unlimited».
- Путь к CLI настраивается: `opencodeUnlimited.cliPath` (по умолчанию из PATH).

Требуется установленный `opencode-unlimited` (см. README корня репо).
