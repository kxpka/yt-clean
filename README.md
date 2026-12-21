# yt-clean

youtube для ios без youtube plus/ytliteplus: [youmod](https://github.com/Tonwalter888/YouMod) (открытый, gplv3) + свой модуль `Tweak/Tweak.x`.

## что делает

- youmod: реклама, фоновое воспроизведение, полка шортс в ленте, вкладки, загрузки, sponsorblock и т.д. при первом запуске модуль включает «без рекламы», «фон» и «скрыть полку шортс»
- `Tweak.x` (раздел **ytclean** в настройках youtube):
  - шортсы убираются везде: лента, поиск, каналы, похожие, вкладка shorts в нижней панели
  - шортсы открываются как обычные видео
  - блок-лист каналов: ⋮ у видео → «заблокировать канал»; видео канала скрываются и не воспроизводятся по ссылке
  - пин-код на все настройки youtube и окна mod (настройки, порядок вкладок по долгому нажатию, sponsorblock)

## патч youmod

`patches/youmod.patch` накладывается при сборке: в интерфейсе youmod называется «mod», убраны блок разработчиков, ссылки на github, версия внизу, ии-фильтр каналов и проверка обновлений. авторы youmod — tonwalter888, g rohit, zomkadev (github.com/Tonwalter888/YouMod).

## сборка

actions → build ipa → run workflow:
- `ipa_url` — прямая ссылка на расшифрованный youtube .ipa
- `min_ios` — пусто, либо например `15.0`, если youtube требует ios новее, чем на телефоне

ipa — в artifacts и в черновике релиза. youmod берётся из сабмодуля, обновить: `git submodule update --remote YouMod`.

лицензия gplv3.
