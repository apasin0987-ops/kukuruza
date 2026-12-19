# AI Proton Router (Docker для серверов с AmneziaWG)

Лёгкий Docker-контейнер для Ubuntu/Debian VPS с уже установленным **AmneziaWG** (`amnezia-awg2`).

Поднимает отдельный WireGuard-интерфейс (`warp`) с изолированной таблицей маршрутизации (`Table = 51820`) и пускает через **ProtonVPN Free** (или любой другой WireGuard-конфиг) **только** выбранные AI-сервисы (**Google Gemini, AI Studio, Antigravity/`agy` CLI, Claude, ChatGPT/OpenAI**).

- **SSH и весь остальной трафик** (YouTube, поиск, сайты, игры, загрузки) идут **напрямую через родной IP VPS**.
- **AmneziaWG на телефоне/ПК менять не нужно** — работает сразу для всех подключённых устройств.
- **Автозащита YouTube и Google Search** (`exclude-domains.txt`) — видео не ломается из-за рассинхрона IP.
- **Мгновенный и чистый откат** одной командой `docker compose down`.

---

## Быстрая установка на новый сервер (с AmneziaWG)

Подключитесь по SSH к серверу и выполните:

```bash
git clone https://github.com/apasin0987-ops/kukuruza.git /opt/ai-proton-router
cd /opt/ai-proton-router
chmod +x install.sh
./install.sh
```

Скрипт `install.sh` сам попросит вставить ваш WireGuard-конфиг от ProtonVPN (сохранит его локально в `proton.conf`), соберёт контейнер, поднимет туннель, настроит маршруты и выведет диагностику (`countryCode` в Google и проверку маршрутов).

*(Либо сначала создайте файл `nano proton.conf`, вставьте конфиг, сохраните и запустите `docker compose up -d --build`.)*

---

## Где взять бесплатный WireGuard-конфиг ProtonVPN

1. Откройте `https://account.protonvpn.com` (бесплатный тариф **Proton VPN Free**).
2. Перейдите в **Downloads → WireGuard configuration**.
3. Выберите:
   - **Platform:** `GNU/Linux`
   - **VPN Accelerator:** `On`, **NAT-PMP:** `Off`, **NetShield:** `Off`
   - **Server:** любой бесплатный `US-FREE` или `NL-FREE`
4. Нажмите **Create** и скопируйте содержимое конфига в `proton.conf`.

> **Безопасность:** файл `proton.conf` добавлен в `.gitignore` и никогда не попадёт в GitHub. Для каждого сервера используйте свой `proton.conf`.

---

## Полезные команды на сервере

**Проверить статус туннеля, внешний IP и страну в Google:**
```bash
docker exec ai-proton-router /app/scripts/check.sh
```

**Добавить или убрать домены:**
Отредактируйте `domains.txt` (или `exclude-domains.txt`) и примените без перезапуска контейнера:
```bash
docker exec ai-proton-router /app/scripts/update-routes.sh
```

**Посмотреть логи контейнера:**
```bash
docker logs -f ai-proton-router
```

**Заменить ключ/сервер ProtonVPN:**
Замените содержимое `proton.conf` и перезапустите контейнер:
```bash
docker compose restart
```

**Полный откат (удаляет интерфейс `warp`, маршруты `proto 42`, `ip rule` и правила `iptables`):**
```bash
docker compose down
```

---

## Переменные окружения (опционально)

При необходимости скопируйте `.env.example` в `.env` и измените параметры:
- `AMNEZIA_BRIDGE` — имя Docker-моста AmneziaWG (по умолчанию `amn0`)
- `IFACE_NAME` — имя WireGuard-интерфейса (по умолчанию `warp`)
- `MTU` / `TCP_MSS` — размеры пакетов под двойной туннель (по умолчанию `1320` / `1240`)
- `REFRESH_INTERVAL` — интервал автообновления ротирующихся IP в секундах (по умолчанию `900` = 15 мин)
