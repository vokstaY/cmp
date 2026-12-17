# Публикация CMP в Microsoft Store — чек-лист

Что уже готово в репозитории:

| Файл | Зачем |
|---|---|
| `packaging/msix/AppxManifest.xml` | Манифест пакета: ассоциации файлов, иконки, `CMP.exe` из консоли |
| `packaging/msix/Assets/` | Иконки всех нужных размеров (генерирует `make-assets.py` из `assets/icon.png`) |
| `packaging/msix/store-identity.json` | Сюда вписать данные из Partner Center (сейчас заглушки) |
| `packaging/msix/build-msix.ps1` | Сборка `.msix` (и локальная подпись для проверки) |
| `docs/store/LICENSING.md` | **Блокер:** GPL libmpv и приватный репозиторий — прочитать первым |
| `docs/store/PRIVACY.md` | Политика конфиденциальности (en + ru) |
| `docs/store/LISTING.md` | Тексты страницы (en + ru), ключевые слова, анкета возраста |
| `THIRD-PARTY-NOTICES.md` | Лицензии сторонних компонентов, кладётся в пакет |
| `src/register.rs` | В Store-версии не пишет в реестр, а открывает страницу CMP в «Приложениях по умолчанию» |

## 0. До Store (решения)

- [x] **Лицензия:** выбрана GPLv3 (путь A). Осталось сделать репозиторий публичным — см. `LICENSING.md`.
- [ ] **Название.** «CMP» почти наверняка уже занято или будет отклонено как слишком общее.
      Резервировать «CMP — Casual Media Player» (запасной вариант: «Casual Media Player»).
      В Partner Center можно зарезервировать несколько имён.
- [ ] **Иконка.** Честно: нарисованная от руки «VIDEO» со стрелкой на чёрном фоне на размерах 16–32 px
      превращается в серый квадрат, а на странице Store выглядит как заглушка. Для Store стоит
      нарисовать простой знак (например, «▶» или буквы CMP) — `make-assets.py` перегенерирует всё за секунду.
- [ ] **Версия 1.0.0.** Store не принимает версию пакета, начинающуюся с 0. Когда плеер будет готов,
      поднять `version` в `Cargo.toml` до `1.0.0`. Дальше каждое обновление в Store — новая версия
      (`1.0.1`, `1.1.0`…), меньше предыдущей нельзя.

## 1. Аккаунт разработчика (делаете вы)

- [ ] Зайти на **https://storedeveloper.microsoft.com** (именно сюда — там бесплатная регистрация
      для частных лиц; через Partner Center напрямую показывается старый платный путь).
- [ ] Тип аккаунта: **Individual**. Он для некоммерческих/хобби-проектов — бесплатный плеер подходит.
      Потом поменять на Company нельзя (только завести новый).
- [ ] Подтверждение личности: паспорт/ID + селфи с телефона.
- [ ] Publisher display name — имя, которое будет видно в Store под названием (можно ник).

## 2. Резерв имени и идентичность пакета (делаете вы)

- [ ] Partner Center → Apps and games → New product → **MSIX or PWA app** → ввести имя → Reserve.
- [ ] Product management → **Product identity**: скопировать в `packaging/msix/store-identity.json`:
  - `Package/Identity/Name` → `IdentityName`
  - `Package/Identity/Publisher` → `Publisher` (вида `CN=XXXXXXXX-XXXX-…`)
  - `Package/Properties/PublisherDisplayName` → `PublisherDisplayName`
  - зарезервированное имя → `DisplayName`
  Эти значения не секретные, их можно коммитить.

## 3. Сборка пакета

На ПК с Rust и Windows SDK (ставится с Visual Studio Build Tools, компонент «Windows 11 SDK»):

```powershell
# libmpv-2.dll положить в target\release\
powershell -ExecutionPolicy Bypass -File packaging\msix\build-msix.ps1 -Build
```

Результат: `dist\msix\CMP_1.0.0.0_x64.msix`. Подписывать для Store не нужно — Microsoft подпишет сам.

## 4. Проверка перед отправкой

Локальная установка (самоподписанный сертификат, один раз спросит права администратора):

```powershell
powershell -ExecutionPolicy Bypass -File packaging\msix\build-msix.ps1 -Build -Sign -Install
```

Проверить в установленной версии:

- [ ] CMP есть в меню «Пуск», иконка нормальная на светлой и тёмной панели задач.
- [ ] ПКМ по .mkv/.mp4 → «Открыть с помощью» → есть CMP, файл открывается.
- [ ] Выделить несколько файлов → «Открыть с помощью» CMP → открываются плейлистом
      (если открывается только один или несколько окон — сообщить, починим через `MultiSelectModel`).
- [ ] Меню «Сделать CMP плеером по умолчанию» открывает «Параметры → Приложения по умолчанию»
      на странице CMP (Windows 11) или общий список (Windows 10).
- [ ] Настройки, позиция воспроизведения и громкость сохраняются между запусками.
- [ ] Отдельная озвучка, субтитры, скриншот на рабочий стол (Shift+S) работают.
- [ ] `CMP.exe видео.mkv` из «Выполнить» (Win+R) открывает файл.
- [ ] Удаление через «Параметры → Приложения» проходит чисто.
- [ ] **Windows App Certification Kit**: запустить `appcert.exe` из Windows SDK
      (`C:\Program Files (x86)\Windows Kits\10\App Certification Kit\appcert.exe`) → Validate Store App
      → выбрать .msix. Это те же автоматические тесты, что делает Store.

Удалить тестовую версию перед установкой из Store: «Параметры → Приложения» → CMP → Удалить.

## 5. Отправка (Partner Center → ваше приложение → Start submission)

- [ ] **Pricing and availability:** Free; рынки — все (или выбранные); видимость — Public
      (для первого раза можно «Private audience» и проверить установку из Store самому).
- [ ] **Properties:** категория Photo & video. Privacy policy URL —
      `https://github.com/vokstaY/cmp/blob/main/docs/store/PRIVACY.md` (работает, когда репозиторий публичный).
      Website — `https://github.com/vokstaY/cmp`, Support contact — `https://github.com/vokstaY/cmp/issues`.
      Галочки системных требований: клавиатура/мышь — рекомендуется.
- [ ] **Age ratings:** анкета IARC (ответы в `LISTING.md`).
- [ ] **Packages:** загрузить `.msix`. Устройства: только Desktop.
- [ ] **Store listings:** English и Русский — тексты из `LISTING.md`, скриншоты (минимум 1, лучше 4),
      Store logos → 1:1 App tile icon `docs/store/store-icon-300.png`.
      **Additional license terms:** `https://github.com/vokstaY/cmp/blob/main/LICENSE`.
- [ ] **Submission options → Restricted capabilities:** для `runFullTrust` ввести обоснование:
      > CMP is a classic Win32 desktop application (Rust + libmpv) packaged with MSIX. It needs full trust
      > to load its bundled playback engine (libmpv-2.dll) and to open media files the user selects.
- [ ] Notes for certification: «Free local video player. No account needed. To test, open any video file.»
- [ ] Submit. Проверка обычно занимает от нескольких часов до 3 рабочих дней.

## 6. Обновления

Поднять версию в `Cargo.toml` → `build-msix.ps1 -Build` → Partner Center → Update → Packages →
загрузить новый .msix, заполнить «What's new» → Submit. Пользователи получат обновление автоматически.

Источники: [бесплатная регистрация](https://learn.microsoft.com/windows/apps/get-started/sign-up),
[политики Store](https://learn.microsoft.com/windows/apps/publish/store-policies),
[требования к пакету](https://learn.microsoft.com/windows/apps/publish/publish-your-app/msix/app-package-requirements),
[скриншоты и логотипы](https://learn.microsoft.com/windows/uwp/publish/app-screenshots-and-images),
[Additional license terms](https://learn.microsoft.com/windows/apps/publish/publish-your-app/add-additional-information),
[ms-settings:defaultapps](https://learn.microsoft.com/windows/uwp/launch-resume/launch-default-apps-settings).
