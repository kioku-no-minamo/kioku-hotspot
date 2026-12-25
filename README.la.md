[English](README.md) | [简体中文](README.zh.md) | [日本語](README.ja.md) | [Español](README.es.md) | **Latina**

# Auto Hotspot Trigger

Modulus Android a KernelSU innixus, qui locum calidum tum demum automatice accendit, cum condiciones **status chargatoris / gradus batteriae**, **temperaturae** et **termini geographici** simul impletae sunt, et eum statim claudit, cum ulla earum deficit. Tantum loci calidi ab hoc modulo aperti clauduntur — **locus calidus, quem ipse manu aperuisti, numquam tangitur**.

- Probatum in: OnePlus 15T (PLZ110) / Android 16 / KernelSU
- Nulla fascicula Termux requiruntur; tempore cursus tantum instrumentis systematis propriis utitur: `sh`, `ip`, `dumpsys`, `cmd` et `app_process`
- Tethering per **TetheringManager** transit (eadem via quam app Settings adhibet), itaque DHCP/NAT more solito agunt et machinae clientium re vera ad interrete accedunt
- Telephonum in loco calido inscriptione fixa **`192.168.1.1`** retinet, ita ut directe per SSH intrare possis

## Facultates

| Facultas | Descriptio |
| :--- | :--- |
| Conspectus nexuum | WebUI recentes nexus ordine inverso enumerat (dominium, portus, protocollum, exitus, octeti; fons: Clash API sing-box). Tange unum ut regulam divisionis componas — interclude, directe per cellulam, aut VPN cogere — quae dominio, suffixo, portui et protocollo aptatur. Regulae in `rules.tsv` habitant et in sing-box ante regulas CN inclusas compilantur |
| Excitatio per condiciones | Accenditur cum telephonum in chargatore est, batteria > 50 %, temperatura intra limites et intra terminos geographicos |
| Contra crebras mutationes | Condiciones non thermicae per 2 vices continuas deficere debent, antequam locus calidus claudatur; defectus thermici eum statim claudunt |
| Loci calidi manu aperti intacti | Vexillum status distinguit inter «a scripto apertus» et «ab utente apertus» |
| Porta fixa | IP alternum `192.168.1.1` et via `local_network` una cum loco calido automatice servantur. MAC AP ad valorem permanentem figitur, ita ut detectores ARP-spoofing apud clientes (Huorong / 360) portam iam non pro oppugnatore habeant; si subnet cum alia interfacie conflictat, IP alternum omittitur potius quam de eo certatur |
| Index permissorum SSH | Subnet loci calidi in indicem permissorum `TERMUX_SSHD` automatice inseritur |
| Locus reutilis | `loc` / `loc --raw` quovis tempore coordinatas currentes reddit |
| Modus coactus | `ah on` / `ah off` — locum calidum omnibus condicionibus neglectis servat, donec ipse eum exstinguas |
| Custodia modi aeronautici | Modus aeronauticus accensus modum coactum superat: locus calidus clauditur et Wi-Fi / Bluetooth / data mobilia exstinguuntur. Status prior (dominus loci calidi, modus coactus, Wi-Fi / Bluetooth / data mobilia) antea in exemplar redigitur et, cum modus aeronauticus clauditur, restituitur, etiam post daemonis restitutionem |
| Unicus introitus | Submandata `ah`: status / on / off / restart / log / loc / clients / ap / pcip / vpn |
| Locus calidus per VPN | Cum VPN detegitur, **transitus et DNS** clientium loci calidi in cuniculum impelluntur, optione IPv6 impediendi ad effusiones prohibendas; quovis tempore per `ah vpn` moderatur; clientes per USB tethering quoque comprehenduntur |
| Transitus loci calidi (sing-box) | Aliquae VPN commerciales (Astrill 4.5.0) **packetos transmissos** abiciunt, quia intra cuniculum nullus uid eos possidet. Transitus ad libitum: transitus clientium in tun sing-box inclusum (`sb0`) intrat; sing-box sockets sub uid 0 denuo instaurat, et VPN superior eos accipit. Wi-Fi + USB comprehendit; uid cursus (`SB_UID`) configurabilis, auto-examen exitus (`SB_PATH_CHECK`) et fail-closed (`SB_REQUIRE_VPN`). `VPN_SHARE=auto` requiritur ut DNS per cuniculum pergat |
| Moderatio clientium | Index permissorum / limitatio clientium / expulsio, omnia per `iptables -m mac` effecta; **normaliter inactiva** (quilibet qui verbum secretum novit adire potest) — eam accende, cum vis «tantum machinas meas» |
| Pagina monitionis captiva | Cum index permissorum activus est, machinae non permissae, quae quamlibet paginam interretialem (HTTP) petunt, ad paginam monitionis localem a modulo inclusam diriguntur, potius quam tacite absciduntur; eam `nc` systematis proprium ministrat, nullis aliis dependenceis additis |
| Interfacies WebUI | WebUI moduli (Material 3): status, moderatio, configuratio, acta, necnon tabula «Machinae» (moderatio clientium, clientes vivi cum transitu cuiusque clientis, transmissio portuum, sumptus energiae) et subsidia in tabula «Configuratio» (moderatio clientium / transmissio portuum / statistica / subsidia); omnia eadem scripta adhibent, nec alterum exemplar logicae iudicii exstat |
| Icona launcher | Modulo installato app comes ~21 KB additur; icona eius in armario applicationum WebUI directe aperit (non rogat ut compendium in pagina principali addatur — ipse eam ex armario trahe, aut `tools/pin.sh` exsequere); root semel in KernelSU Manager concede |
| Notificatio permanens | Notificatio nativa permanens (ab app comite emissa): status, **numerus clientium**, **transitus sursum/deorsum**, batteria, VPN, necnon «Aperi WebUI» / «Commuta modum coactum»; notificationem systematis de loco calido substituit |
| Localizatio | Verba app/notificationum: Sinica simplificata / Iaponica / Anglica; WebUI: Sinica simplificata / Iaponica / Anglica / Hispanica (ac insuper stratum Latinum iocosum, `la`). WebUI initio linguam systematis sequitur; bulla linguae ordine commutat: Sinica → Iaponica → Hispanica → Latina → Anglica (in localStorage servatur). |

## Initium celer

Omnia opera cotidiana sub uno mandato `ah` sunt (quod in Termux exsequere):

```bash
ah status     # summarium: modus / daemon / batteria / locus calidus / inscriptio / clientes / locus
ah on         # locum calidum vi accende (omnibus condicionibus neglectis)
ah off        # exi modo coacto
ah vpn status # num transitus loci calidi per VPN eat (on / off / detect)
ah restart    # daemonem restitue post configurationem mutatam
ah loc        # locus praesens
ah help       # omnia submandata
```

Singula vide in [03 Operationes](docs/03-operations.md). Si mavis mandata non scribere, adhibe **KernelSU Manager → Modules → Kioku Hotspot → WebUI** (usus WebUI et diagnosia: § 6.2).

Modulo installato app comes «Kioku Hotspot» additur, ita ut icona in armario applicationum appareat; eam tangens WebUI aperitur. **Non** rogat ut compendium in pagina principali addatur — ipse iconam ex armario trahe, aut `tools/pin.sh` exsequere. Si root petit, in KernelSU Manager sub «Superuser» **Kioku Hotspot** accende, et deinde statim aperietur. Vide § 6.3.

> **Nota, cum ex hoc repositorio installatur**: `companion/AutoHotspot.apk` a `.gitignore` excluditur, ita ut exemplar recens eum non contineat, et gradus iconae paginae principalis **tacite omittitur** (modulus ipse recte fungitur). Si iconam vis, semel illud aedifica: `cd companion && ./build.sh`. Vide [05 Componentes denuo aedificare](docs/05-build.md) §9.

```bash
# 1) Configurationem muta: centrum/radius terminorum, limen batteriae, limen temperaturae
vi /data/adb/modules/auto_hotspot/config.conf

# 2) Daemonem restitue (post configurationem mutatam necessarium est)
su -c 'sh /data/adb/modules/auto_hotspot/tools/restart.sh'

# 3) Acta sequere
tail -f /data/local/tmp/auto_hotspot.log

# 4) Statum inspice (instantiae / batteria / locus calidus / locus / acta recentia)
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'
```

Omnia in exordio systematis automatice incipiunt; nihil ulterius agendum est.

## Documentatio

Index plenus est in **[docs/README.md](docs/README.md)** (per propositum / per numerum / per cursum lectionis perscrutare).

> Documenta infra nunc lingua Sinica simplificata scripta sunt.

| Documentum | Contenta |
| :--- | :--- |
| [01 Architectura](docs/01-architecture.md) | Fluxus exsecutionis, arbor fasciculorum moduli, fascicula tempore cursus |
| [02 Configuratio et logica iudicii](docs/02-config.md) | Omnis optio, algorithmi chargatoris/temperaturae/loci, dominium loci calidi |
| [03 Operationes](docs/03-operations.md) | Restitutio, status, probatio loci, deinstalatio, usus WebUI et diagnosia |
| [04 Interna et insidiae](docs/04-internals.md) | 21 notae implementationis (redactio, uid 1000, tabulae itinerum, unitates zonae thermicae …) |
| [05 Componentes denuo aedificare](docs/05-build.md) | Fontes et gradus aedificationis `GetLoc` / `StartTether`; descensus sing-box, `sbwrap`, fasciculus ZIP editionis |
| [06 Quaestiones frequentes / secretum / compatibilitas](docs/06-faq.md) | Tabula vitiorum, notae secreti, compatibilitas versionum |
| [07 Diagnosia](docs/07-troubleshooting.md) | 15 vitia in praxi: signum → diagnosis → remedium |
| [08 Mandata diagnostica](docs/08-commands.md) | Mandata usitata, in telephono et in PC |
| [09 Tabula autoexaminis](docs/09-checklist.md) | Signum → prius inspice → causa usitata |
| [12 Transitus loci calidi per VPN](docs/12-vpn-share.md) | Quomodo operetur, configuratio, `ah vpn`, testimonia mensurata, diagnosia |
| [14 Portabilitas inter ROM / inter machinas](docs/14-portability.md) | Strata dependentiarum, matrix compatibilitatis, index translationis |
| [15 Moderatio clientium / pagina captiva / transmissio portuum / statistica / subsidia](docs/15-advanced.md) | Index permissorum / limitatio / expulsio, pagina directionis pro machinis non permissis, transmissio portuum DNAT, statistica energiae, subsidia configurationis, tabula Machinae WebUI |
| [16 Transitus loci calidi (sing-box)](docs/16-tunshare.md) | Cur Astrill packetos transmissos abiciat, architectura transitus `sb0`, `SB_UID` / auto-examen itineris / fail-closed, licentia |

**Documenta addita** (notae investigationis originales)

| Documentum | Contenta |
| :--- | :--- |
| [10 Investigatio acuminis latentiae Wi-Fi](docs/10-latency-case.md) | Notae in situ: causa radicis erat perscrutatio in fundo Windows WLAN AutoConfig; post `netsh wlan set autoconfig enabled=no` p90 ab 100 ms ad 6 ms descendit |
| [11 Enchiridion indiciorum latentiae](docs/11-latency-fingerprints.md) | Index brevis ad consultandum: «Signum → suspectus → mandatum probandi» |

## Dispositio moduli

```
/data/adb/modules/auto_hotspot/
├── module.prop
├── README*.md           Index Anglicus + versiones Sinica / Iaponica / Hispanica / Latina
├── config.conf          configuratio (coordinatae et verbum secretum — numquam divulganda)
├── config.conf.example  exemplar configurationis
├── daemon.sh            ansa principalis: condiciones aestimat + locum calidum commutat
├── vpnshare.sh          transitum loci calidi per VPN dirigit (applicare / revocare / status / probare)
├── tunshare.sh          transitum clientium per sing-box (sb0) refert, ut VPN superior eum accipiat
├── conf/singbox.json    configuratio sing-box (tun in, directe out, sine auto_route)
├── bin/                 sing-box (non in git; deducitur) + sbwrap (ex src/sbwrap.c aedificatur)
├── LICENSES/ THIRD-PARTY.md  notitiae tertiarum partium (sing-box, dnsmasq, bibliothecae WebUI)
├── service.sh           introitus exordii: apparatum praeparat et daemonem incipit
├── customize.sh         uncus installationis: app iconae/notificationis installat + potestatem notificationis praeconcedit
├── uninstall.sh         uncus deinstalationis: notificationem tollit + app comitem removet
├── companion/           app iconae launcher (fontes + APK praeparatum)
│   ├── AutoHotspot.apk  ~21 KB, iconam tange → WebUI ut root aperitur; notificationem quoque nativalem possidet
│   ├── build.sh         aedificatio unius ictus per aapt2 + d8 + apksigner
│   └── src/ res/        fontes et facultates Java
├── webroot/             WebUI qualis administro / iconae launcher offertur (Material 3)
│   ├── index.html       pagina shell; fasciculum infra onerat
│   ├── assets/          index-<hash>.js + style-<hash>.css — fructus aedificationis webui/
│   └── api.sh           dorsum: status tantum legendus + actiones ad scripta iam exstantia transfert (sine reimplementatione)
├── docs/                documentatio (01–79; index in docs/README.md)
├── portal/
│   └── index.html       pagina monitionis captiva (quam machinae non permissae vident)
├── tools/
│   ├── ah.sh            omnia submandata `ah`
│   ├── restart.sh       daemonem restituit
│   ├── killdaemon.sh    omnem instantiam praecise interimit
│   ├── status.sh        status uno obtutu
│   ├── smoke.sh         probatio fumosa ante/post installationem (syntaxis, fascicula, constantia cursus)
│   ├── forceap.sh       modus coactus: locum calidum omnibus condicionibus neglectis accendit (on/off/status)
│   ├── pcip.sh          IP currentem clientis loci calidi per MAC quaerit
│   ├── clients.sh       moderatio clientium: index permissorum / limitatio / expulsio / pagina monitionis
│   ├── portal.sh        servus paginae monitionis captivae (toybox nc, uno portu)
│   ├── portfwd.sh       transmissio portuum (nat DNAT + FORWARD accept)
│   ├── stats.sh         summae per diem: duratio / sessiones / apex / energia / temperatura maxima
│   ├── netmon.sh        statistica transitus: octeti per clientem + ordo dominiorum approximatus
│   ├── diy.sh           acervus soft-AP manualis (sine system_server); `ah diy`
│   ├── backup.sh        subsidia configurationis / restitutio
│   ├── notify.sh        notificatio permanens (ad app emissa) + notificatio systematis de loco calido supprimitur
│   ├── ui.sh            WebUI aperit (idem ac iconam launcher tangere)
│   ├── pin.sh           iconam paginae principalis manu addit
│   ├── l10n.sh          detectio linguae / efficit ut descriptio chartae moduli linguam systematis sequatur
│   ├── vpn.sh           introitus CLI pro loco calido per VPN
│   ├── build-sbwrap.sh  bin/sbwrap ex src/sbwrap.c compilat (Termux / in machina)
│   ├── fetch-singbox.sh sing-box staticum officiale in bin/ deducit
│   ├── build-release.sh fasciculus editionis: deducit + componit + probat + SHA256SUMS
│   └── package.sh       fasciculum flashabilem ex albo constru — latus dev (vide 05 §11)
├── getloc/classes.dex   pars loci
└── tether/classes.dex   pars commutationis loci calidi (TetheringManager)
```

Fontes in hoc repositorio servati sed sub `/data/adb/modules/auto_hotspot/` **non** installati:

| Semita | Contenta |
| :--- | :--- |
| `webui/` | Fontes WebUI (Vite + Lit + `@material/web`); `npm run build:mod` `webroot/` denuo generat |
| `src/` | Fontes Java `getloc/` et `tether/`, necnon `sbwrap.c` (reductor privilegiorum pro sing-box) |
| `legacy/` | WebUI unius fasciculi ante 1.22, tantum referendi causa servata |

`webroot/` est **fructus aedificationis**: interfaciem in `webui/src/` muta, numquam in `webroot/assets/*.js`. Vide [05 Componentes denuo aedificare](docs/05-build.md) §10.

## Historia mutationum

Tantum editiones recentes. Historia plena: [docs/CHANGELOG.md](docs/CHANGELOG.md) (Anglice) · [Archivum Sinicum](docs/CHANGELOG.zh.md) · [Archivum Iaponicum](docs/CHANGELOG.ja.md); notae cuiusque editionis et documenta currentia in [docs/README.md](docs/README.md) enumerantur.

| Versio | Mutationes |
| :--- | :--- |
| 2.08 | **Force modus per tempora + auto-exitus**: optiones provectae novae sinunt Force modum per plures horas locales sponte accendi (et per mediam noctem; modus manualis non tangitur) atque in Status petere tempus finis — usque ad manum / 1h / 3h / horas proprias — cum capsula «ne amplius roges». Tempus residuum in Status et nuntio ostenditur. Regulae portarum in gruppo portae transitus eduntur et ibi latent cum res clausa est. Nuntius cum punto accessus accenso ad summum semel per minutam renovatur, in statione autem non renovatur (status fixus cum buttonibus WebUI / Force modus).  In Status, Disponibilitas et Stabilitas plicantur et post Hotspot per VPN et Locatio ponuntur. [docs/80](docs/80-force-mode-schedule-auto-off-notify.md) |
| 2.07 | **Documenta et linguae expolitio**: lege-me nunc etiam Hispanice et Latine (quinque linguae), cum brevibus notis recentium editionum; tota historia in `docs/CHANGELOG*.md` condita est. WebUI nunc plenam localizationem Hispanicam (`es`) habet pro dictionario, regulis dynamicis, lineis actuum et unitatibus; butto linguae nunc sic vertit: 中文 → 日本語 → Español → Latina → English, sine duplici Anglico systematis. [docs/79](docs/79-multilingual-readmes-spanish-l10n-language-cycle.md) |
| 2.06 | **Restitutio fail-open viam cuniculi confirmat; admonitio de restitutione DNS dividitur**: restitutio nunc phasem pendentem intrat (`fail_open=0` netctl rogat ut vias restituat, dum pessulus positus manet et DNS in fonte superiore subsidiario manet). Solum `path=relay` (20450→sb0) restitutionem perficit et DNS ad fontem priorem revocat; si 120 s exspirant, ad fail-open transit. Novi numeratores `dns_restarts_unexpected_1h` / `dns_restarts_switch_1h` restitutiones inopinatas ob defectum a normalibus commutationibus fontis superioris in modo fail-open separant; admonitiones tantum illas numerant. |
| 2.05 | **Causa radicis «S-hang» DNS sublata**: dnsmasq in modo debug `--no-daemon` currebat, qui pro TCP non bifurcat; itaque unica ansa eventuum eius, dum responsum TCP a fonte superiore legit, obstructa manebat (UDP 5353 Recv-Q cumulabatur). Nunc cum `--keep-in-foreground`, `--log-facility=-` incluso, et `--pid-file` explicito currit; portus 5354 eodem modo sanatus est. |
| 2.04 | **Migratio nominis**: nomen app, moduli et package in **Kioku Hotspot** / `com.kiokunominamo.autohotspot` mutatum est; launcher, notificatio, compendia, WebUI et charta «De hoc» renovata sunt. |
| 2.03 | **Interrogatio notificationis loci calidi diminuta**: `SOFTAP_NOTIFY_OPT` (normaliter accenditur) interrogationem notificationis loci calidi ColorOS a 3 s ad 30 s extollit; configurabilis in WebUI → Advanced → Notificationes. |

Singula vide in [docs/78](docs/78-failopen-recovery-confirm-and-dns-alert-split.md), [docs/76](docs/76-dns-s-hang-tcp-no-daemon-fix.md), [docs/75](docs/75-companion-rebrand-kioku-hotspot.md) et [docs/73](docs/73-softap-notify-adv-config.md).

## Notitia secreti

`config.conf` continet **locum ad 8 decimales exactum** (ad mensuram millimetrorum) et **verbum secretum loci calidi**.

- Tantum `config.conf.example` in repositorio ponitur (coordinatae `0.0`, verbum secretum `CHANGE_ME`); `.gitignore` `config.conf` excludit
- Antequam acta diagnosia divulges, dele versum `geofence ...` et versum coordinatarum `✓ location ...`

## Notae evolutionis

Hoc consilium ab auctore excogitatum et ope adiutoris AI programmandi effectum est.

- Architectura, logica iudicii, eliminatio vitiorum et diagnosia: auctor
- Partes codicis, emendatio et refactorizatio documentorum: ope AI factae, ab auctore recognitae et probatae
- Omnis codex in machina vera exsecutus et probatus est (OnePlus 15T / Android 16 / KernelSU)

AI instrumentum est; responsabilitas penes hominem manet. Auctor responsabilis est pro rectitudine et securitate programmatis.

## Licentia

**Codex proprius** huius consilii sub [MIT License](LICENSE) divulgatur.

Componentes tertiarum partium licentias suas servant: executabiles `sing-box` (GPL-3.0-or-later) et `dnsmasq` (GPL-2.0-or-later) inclusi processus separati sunt, atque bibliothecae frontend in WebUI inclusae (Lit, Material Web, etc.) sub BSD-3-Clause, Apache-2.0, MIT et 0BSD sunt. Singula et textus plenos vide in [THIRD-PARTY.md](THIRD-PARTY.md) et [LICENSES/](LICENSES/). Editiones usque ad `59cf6e3` (correctio «S-hang» in 2.05) sub GPL-3.0 manent.

---

*Ultima recognitio: 2026-12-25 (v2.08)*
