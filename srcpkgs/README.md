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
kopiujesz `ModemManager-<wersja>` i `libmm-glib-<wersja>`, potem w tym katalogu
`xbps-rindex -a *.xbps`. Stare pliki usuń: `tests/test_peripherals.sh` pilnuje, żeby
wersja pakietów zgadzała się z szablonem.

Nowszy commit z `main`: w szablonie zmień `_commit`, datę w `version` i `checksum`
(`xgensum -i` z pakietu `xtools` albo `sha256sum` pobranego archiwum).

### Gdy aktualizacja systemu staje na tym pakiecie

xbps odmawia całej transakcji, gdy Void podbije bibliotekę (np. `libqmi`), a nasz
pakiet wymaga starej. Do wyboru: przebudować pakiet jak wyżej i zainstalować
(`sudo xbps-install -yu -R hostdir/binpkgs libmm-glib ModemManager`) albo wrócić do
wersji Voida, bez LTE:

```bash
sudo xbps-install -Sf ModemManager-1.24.2_1 libmm-glib-1.24.2_1
```
