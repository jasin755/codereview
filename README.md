# Code Review – macOS aplikace pro obří PR

Nativní (SwiftUI + AppKit) klient pro review obrovských GitHub PR, kde webové rozhraní nestačí
(tisíce souborů a statisíce změněných řádků).

## Spuštění

Projekt je `CodeReview.xcodeproj` v novém JSON formátu (`project.xcproj`, Xcode 27.2+). Zdrojáky a testy jsou
v synchronizovaných složkách (`Sources/CodeReview`, `Tests/CodeReviewTests`): nové soubory stačí uložit na disk, do projektu
se nepřidávají.

- **Vývoj:** otevři `CodeReview.xcodeproj` v Xcode, schéma *CodeReview*, ⌘R / ⌘U.
- **Sestavení pro běžné používání:**

```bash
./scripts/bundle.sh && open build/CodeReview.app
```

`bundle.sh` udělá Release build přes `xcodebuild` a výsledek přepodepíše. Skript podepisuje identitou „Apple Development“ (nebo `CODESIGN_IDENTITY=…`), takže podpis je stabilní a v Klíčence stačí
jednou zvolit **Vždy povolit**. Ad-hoc podpis by se měnil s každým buildem a Klíčenka by se ptala pořád dokola.

Ikona aplikace je dokument Icon Composeru (`Resources/AppIcon.icon`, vrstvy v SVG), zařazený přímo v app targetu.

Nastavení (⌘,):
- **GitHub token**: classic PAT (`ghp_…`) se scope `repo`. Fine-grained tokeny musí schválit admin organizace, classic ne.
  Pro SAML SSO ho autorizuješ sám: Settings → Developer settings → Tokens (classic) → *Configure SSO* → *Authorize*.
  Když chybí, použije se `gh auth token`.
- **Claude token**: `claude setup-token` → vložit. AI běží přes Claude Code CLI (`claude -p`, stream-json, `--resume`).
- **AI poskytovatel**: *Claude* nebo *GitHub Copilot* (Copilot CLI: `copilot -p --output-format json`, kontext přes `--session-id`).
  Copilot se přihlašuje přes `copilot login` (nebo volitelný fine-grained PAT s oprávněním *Copilot Requests*), model se volí
  v Nastavení (`auto` nebo konkrétní ID, např. `claude-sonnet-5.5`, `gpt-6.2-sol`). Konverzaci může dál vést jen ten, kdo ji
  začal – po přepnutí poskytovatele začne nová.

## Seznam pull requestů

Po startu se ukážou otevřené PR ze sledovaných repozitářů. V Nastavení → *Pull requesty* se volí, jestli ze **všech**, kam má
token přístup, nebo **jen z vybraných** (přidat jde i cizí veřejný repozitář).

- **Sekce**: všechny otevřené, *Čeká na moje review* (i přes tým), moje a nedávno otevřené v aplikaci (i zavřené a sloučené); pod
  nimi jednotlivé repozitáře.
- **Hledání** (`⌘F`) prochází název, popis, číslo, větve, autora a tagy bez ohledu na háčky a čárky; musí sedět všechna slova.
  Když se shoda najde jen v popisu, ukáže se ten řádek. `↑` `↓` vybírá, `⏎` otevře. Vložená adresa PR ho otevře rovnou.
- **Filtry**: autoři (kterýkoli z vybraných), tagy (všechny vybrané / aspoň jeden), skrytí konceptů. U každé hodnoty je počet PR.
  Filtry se pamatují i do dalšího spuštění, hledaný text ne.
- U každého PR je vidět, kolik souborů už je zobrazených, kolik komentářů čeká na odeslání a jestli přibyly commity.
- **Zpět** z PR vede *Seznam PR* v postranním panelu, šipka v liště nebo `⌘[`. Poslední tři review zůstávají v paměti, takže se
  otevřou hned na stejném místě, a odesílání i odpověď asistenta běží dál (průběh je vidět v seznamu).
- Seznam se načítá přes GraphQL (víc repozitářů jedním dotazem; co GitHub nestihne, zkusí se po menších částech), obnovuje se
  po startu, po návratu a každých 5 minut. Poslední podoba je v `pulls.json`, takže je po startu vidět hned.

## Jak to funguje

- **Diff lokálně přes git**: blobless bare clone (`~/Library/Application Support/CodeReview/repos`), fetch `refs/pull/N/head`
  a base větve, `git diff merge-base..head`. Žádný limit 3 000 souborů ani useknuté patche.
- **Viewed stav** je vázaný na blob SHA souboru a uložený v JSON (`reviews/<owner>_<repo>_<n>.json`, atomický zápis).
  Když se soubor po zobrazení změní, je oranžový („změněno od zobrazení“).
- **Celý PR / Od mého zobrazení**: druhý režim ukazuje u už zobrazených souborů jen diff od zobrazené verze.
- **Změny od komentáře**: u každého komentáře je uložená verze souboru, takže jde zobrazit, co autor změnil.
- **Stejné změny**: hunky se stejnými +/− řádky se rozpoznají napříč soubory. Stačí zkontrolovat jeden a ostatní hromadně označit.
- **Filtry souborů**: textový filtr umí víc výrazů najednou (všechny musí platit), glob (`*.swift`, `Modules/**/*View.swift`)
  a vyloučení přes `!` (`!Tests`). Tlačítko *Typ* filtruje podle typu změny (přidané/změněné/smazané/přejmenované) a přípon
  (jen vybrané / kromě vybraných). Vše vyfiltrované jde jedním klikem označit jako zobrazené / nezobrazené, s možností *Vrátit*.
- **Skip vzory** (snapshoty, xcassets, generované soubory) jde hromadně označit jako zobrazené.
- **AI**: Claude pracuje v checkoutu PR head a dostane `files.tsv`, `pr.diff` a `context.md`. Nálezy vrací v bloku `findings`
  už rozdělené do skupin podle druhu problému, každou s jedním společným komentářem. Okno hromadného komentování má skupiny
  vlevo a komentář + místa vybrané skupiny vpravo; skupiny jde přejmenovat a sloučit, nálezy přesouvat. Komentář jde přidat
  jen k vybrané skupině (⇧⌘⏎) i ke všem najednou (⌘⏎); okno zůstane otevřené a přejde na další skupinu. Úryvky kódu jdou
  posouvat do strany a označovat. Když Claude skupiny
  nevrátí (starší odpovědi), roztřídí se nálezy samostatným krátkým dotazem. Rozpracovaný stav se ukládá ke zprávě v chatu.
- **Soubory k označení jako viewed (AI)**: na zadání typu „najdi soubory, kde se nezměnilo nic důležitého“ vrátí asistent blok
  `files` – skupiny celých souborů s důvodem. Okno je ukáže po skupinách s náhledem diffu; označí je až uživatel (`⇧⌘⏎`
  skupinu, `⌘⏎` vše) a jde to vrátit. Druh změny (jen přejmenování / bílé znaky / komentáře / importy) počítá aplikace přímo
  z diffu, ne AI. Soubory s víc než 40 změněnými řádky kódu a soubory změněné od odpovědi nejsou předvybrané.
  Stejně jde projít i odpověď s nálezy (tlačítko v chatu i v okně nálezů), u každého nálezu je navíc přepínač *Viewed*.
  Instrukce si Claude Code ukládá na začátku konverzace; když se s novou verzí aplikace změní, pošlou se s dalším dotazem.
  Soubory se předávají krátkými ID z `files.tsv` (stálá i po nových commitech), celé druhy jako `kind:imports`.
- **Jiné PR a repozitáře v dotazu (AI)**: zadání typu „tenhle PR řeší připomínky z `https://github.com/o/r/pull/12`, zkontroluj,
  co se opravilo“ funguje pro každý PR i repozitář, kam má GitHub token přístup. Asistent sám na síť nemůže; odkazovaný PR
  (adresa, `o/r#12`, `PR #12`) stáhne aplikace ještě před dotazem do `ai/<PR>/references/` – vlákna připomínek s rejstříkem,
  konverzaci, popis, diff, commity a u stejného repozitáře i rozdíl komentovaných souborů proti otevřenému PR. U cizího
  repozitáře je navíc checkout. Když asistent potřebuje další, vrátí blok `fetch`, aplikace ho stáhne a konverzace pokračuje
  (nejvýš třikrát na dotaz). Nová konverzace začíná s čerstvě staženými daty.
- **Výběr textu v diffu**: tažením přes řádky, dvojklik vybere slovo, trojklik řádek, ⇧-klik výběr rozšíří, `⌘C` kopíruje
  (bez vybraného textu zkopíruje vybrané řádky). Pravým tlačítkem jde výběr nebo symbol pod myší rovnou *vložit do chatu
  s Claudem*. Řádky pod výběrem se zároveň vyberou, takže `c` / `a` fungují na stejném rozsahu.
- **Celý soubor**: tlačítko *Celý soubor* v hlavičce souboru, klávesa `f` nebo pravé tlačítko na řádku otevře celý soubor
  (verze z PR) se změnami vyznačenými na místě – přidané řádky zeleně, smazané červeně mezi nimi, čísla starých i nových
  řádků. Otevře se na vybraném řádku, mezi změnami jde skákat `⌥↑` / `⌥↓`, smazané řádky jde skrýt, text jde označit a kopírovat.
  Komentovat jde přímo v něm: klik na číslo řádku (nebo označit řádky a `c`) otevře editor přes kód, ikonka u řádku
  s komentářem ho upraví (u vlákna z GitHubu odpoví). Okno se přitom nezavírá. Hledání v souboru: `⌘F`, `⏎` / `⌘G` další
  výskyt, `⇧⌘G` předchozí, `Esc` hledání smaže. `⌘-klik` na symbol otevře definici / použití jako v diffu (panel přes soubor,
  *Zpět na soubor* ho zavře; u definice ve stejném souboru *Ukázat v celém souboru*).
- **Obrázky**: klik na obrázek v diffu, tlačítko *Zvětšit obrázek* nebo `f` ho otevře přes celé okno – verze Před a Po vedle sebe
  nebo jednotlivě (mezerník je střídá na stejném místě), zoom gestem, dvojklikem a ⌘+ / ⌘− / ⌘0 / ⌘1, posun tažením,
  ← → další obrázek v PR, `v` označí jako zobrazené
- **Moje komentáře**: tlačítko v postranním panelu vypíše neodeslané i odeslané komentáře (stejný text na více místech jen
  jednou), hledá v textu i cestě bez ohledu na háčky a čárky a u každého ukáže kód a editor. Text jde opravit na jednom místě,
  nebo na všech najednou. Seznam se otevře i z okna *Odeslat review* kliknutím na komentář a z diffu přes *Upravit na GitHubu…*.
  U odeslaných se text mění rovnou na GitHubu (u konverzace PR společný komentář pro všechna jeho místa), jeden zápis za 1,2 s;
  po zastavení nebo chybě má zbytek dál starý text a další uložení pokračuje. Co mezitím někdo změnil na webu, appka nepřepíše.
- **Review** se odesílá jako GitHub review (inline komentáře po dávkách 50). Řádky mimo diff odejdou jako komentáře k souboru.
  Co GitHub nedovolí připsat k řádku (u PR nad 3 000 souborů často všechno), jde do konverzace PR – jeden komentář pro každý
  text se seznamem míst. Posílá se nejvýš jeden zápis za 1,2 s a 450 za hodinu; když GitHub přesto ohlásí limit, appka počká
  a pokračuje sama. Když GitHub dávku nestihne (502 po 10 s), appka ověří, co na PR přesto přibylo, a pošle zbytek po menších
  dávkách (u velkých PR začíná na 10 komentářích). Každý výsledek se hned ukládá, takže po zastavení nebo chybě další pokus pokračuje zbytkem a nic nepošle
  dvakrát. Souhrn a verdikt odchází jako poslední.

## Navigace v kódu (⌘-klik)

Po načtení PR se na pozadí udělá checkout PR head a postaví se index Swift deklarací (typy, extensions, metody, properties,
enum case). **⌘-klik** funguje jako v Xcode: na použití/volání otevře definici, na samotné deklaraci (`struct Foo`, `func bar`) ukáže použití. Při držení ⌘ se symboly, na které jde kliknout, podtrhnou. Když index ještě není hotový, náhled počká a otevře se sám. V náhledu jde dál
⌘-klikat nebo dvojklikat, `⌘[` vrací zpět, k dispozici je *Najít použití* (git grep), *Ukázat v diffu* a *Otevřít v Xcode*.
Je to rychlý index bez kompilátoru: lokální proměnné a symboly ze systémových frameworků nezná a u přetížených jmen nabídne
seznam kandidátů (produkční zdrojáky před testy, dokumentací a demy).

## Klávesy (v diffu)

`j`/`k` další/předchozí soubor · `n` další nezobrazený · `v` viewed · `x` sbalit · `c` komentář k výběru · `a` zeptat se Clauda na výběr.
Klik do čísel řádků = komentář, shift-klik = rozsah.

## Testy

```bash
xcodebuild -project CodeReview.xcodeproj -scheme CodeReview test        # unit testy (nebo ⌘U v Xcode)
TEST_RUNNER_CR_INTEGRATION=1 xcodebuild -project CodeReview.xcodeproj -scheme CodeReview test \
  -only-testing:CodeReviewTests/IntegrationTests                         # veřejný PR z GitHubu
TEST_RUNNER_CR_PERF_DIFF=/cesta/k/velkemu.diff xcodebuild -project CodeReview.xcodeproj -scheme CodeReview test \
  -only-testing:CodeReviewTests/PerfTests
```

Testy běží uvnitř aplikace (hostované), Klíčenku přitom aplikace nečte.
