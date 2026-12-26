# yt-clean

youtube для ios без youtube plus/ytliteplus: [youmod](https://github.com/Tonwalter888/YouMod) (открытый, gplv3) + свой модуль `Tweak/Tweak.x`.

## что делает

- youmod: реклама, фоновое воспроизведение, полка шортс в ленте, вкладки, загрузки, sponsorblock и т.д. при первом запуске модуль включает «без рекламы», «фон» и «скрыть полку шортс»
- `Tweak.x` (настройки youtube → mod → настройки mod → блок **ytclean**):
  - шортсы убираются везде: лента, подписки, поиск, каналы, похожие, история просмотров, вкладка shorts в нижней панели
  - шортсы открываются как обычные видео
  - блок-лист каналов: ⋮ у видео → «заблокировать канал»; видео канала скрываются и не воспроизводятся по ссылке
  - пин-код на все настройки youtube и окна mod (настройки, порядок вкладок по долгому нажатию, sponsorblock)
  - ссылки youtube.com / m.youtube.com / youtu.be, которые приложение отдаёт системе, открываются в самом приложении
- safari-расширение «открыть в youtube» (`Extension/`, поверх [openyoutubesafariextension](https://github.com/BillyCurtis/OpenYouTubeSafariExtension)): переподписанному youtube ios не отдаёт universal links, поэтому ссылки из других приложений открываются в safari, а расширение переводит их в приложение (видео, шортсы — как обычные видео, каналы, плейлисты, `t=`). включить: настройки → safari (на ios 18+ настройки → приложения → safari) → расширения → «открыть в youtube» → вкл, доступ к сайтам — «разрешить». в telegram ссылки должны открываться в safari, а не во встроенном браузере

## патч youmod

`patches/youmod.patch` накладывается при сборке: в интерфейсе youmod называется «mod», убраны блок разработчиков, ссылки на github, версия внизу, ии-фильтр каналов и проверка обновлений, добавлен блок ytclean в «настройках mod». авторы youmod — tonwalter888, g rohit, zomkadev (github.com/Tonwalter888/YouMod).

## сборка

actions → build ipa → run workflow:
- `ipa_url` — прямая ссылка на расшифрованный youtube .ipa
- `min_ios` — пусто, либо например `15.0`, если youtube требует ios новее, чем на телефоне

ipa — в artifacts и в черновике релиза. youmod берётся из сабмодуля, обновить: `git submodule update --remote YouMod`.

лицензия gplv3.
