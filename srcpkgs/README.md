# Szablony xbps-src

Pakiety, których repo Voida nie ma w potrzebnej wersji. Szablon leży w
`srcpkgs/<pakiet>/`, tak jak w `void-packages`, a zbudowany pakiet w `data/`,
skąd bierze go instalator.

## ModemManager (modem Intel XMM7360 / Fibocom L850-GL)

Wydanie 1.24.2 z repo Voida nie obsługuje tego modemu, a obsługa jest dotąd tylko
na `main`. `install_wwan_tools` instaluje `data/modemmanager/`, gdy wykryje
urządzenie 8086:7360. Wersja `1.25.95.<data commita>` jest niższa niż 1.26.0, więc
zwykłe `xbps-install -Su` samo przejdzie na wydanie z repo Voida.

### Budowanie

Bez roota, na Voidzie x86_64, z głównego katalogu tego repo:

```bash
git clone --depth 1 https://github.com/void-linux/void-packages.git ~/.cache/void-packages
cp -r srcpkgs/ModemManager ~/.cache/void-packages/srcpkgs/
cd ~/.cache/void-packages
./xbps-src binary-bootstrap
./xbps-src -Q pkg ModemManager
```

Pakiety lądują w `~/.cache/void-packages/hostdir/binpkgs/`. Do `data/modemmanager/`
kopiujesz `ModemManager-<wersja>` i `libmm-glib-<wersja>`. Najpierw usuń stamtąd stare
pakiety i `x86_64-repodata`, na końcu `xbps-rindex -a *.xbps`. `tests/test_peripherals.sh`
pilnuje, żeby wersja pakietów zgadzała się z szablonem.

**Każda przebudowa tego samego commita = wyższy `revision` w szablonie.** Bez tego xbps
uznaje pakiet za aktualny i nic nie instaluje, a `xbps-rindex` zostawia w indeksie starą sumę.

Nowszy commit z `main`: w szablonie zmień `_commit`, datę w `version`, `checksum`
i ustaw `revision=1`
(`xgensum -i` z pakietu `xtools` albo `sha256sum` pobranego archiwum).

### Gdy aktualizacja systemu staje na tym pakiecie

xbps odmawia całej transakcji, gdy Void podbije bibliotekę (np. `libqmi`), a nasz
pakiet wymaga starej. Do wyboru: przebudować pakiet jak wyżej (z wyższym `revision`)
i zainstalować (z katalogu `void-packages`: `sudo xbps-install -yu -R hostdir/binpkgs libmm-glib ModemManager`) albo wrócić do
wersji Voida, bez LTE:

```bash
sudo xbps-install -Sf ModemManager libmm-glib
```
