#!/usr/bin/env bash
# build-recovery.sh
# Constroi o "Pires Recovery": uma ISO leve de resgate, com interface grafica azul
# estilo TWRP (arraste para confirmar): backup, restaurar, consertar boot, particoes,
# recuperar arquivos. Se a interface nao abrir, cai num menu de texto.
# Roda dentro de um container Debian 12 (bookworm) no GitHub Actions.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo ">> Instalando as ferramentas de build..."
apt-get update
apt-get install -y live-build debootstrap squashfs-tools xorriso cpio \
  syslinux syslinux-common isolinux mtools dosfstools \
  grub-efi-amd64-bin grub-pc-bin ca-certificates

rm -rf recovery-build
mkdir recovery-build
cd recovery-build

echo ">> Configurando o live-build..."
lb config \
  --distribution bookworm \
  --architectures amd64 \
  --archive-areas "main contrib non-free non-free-firmware" \
  --binary-images iso-hybrid \
  --debian-installer none \
  --memtest none \
  --apt-indices false \
  --iso-application "Pires Recovery" \
  --iso-volume "PIRES_RECOVERY" \
  --iso-publisher "Pires Project" \
  --image-name "Pires-Recovery" \
  --bootappend-live "boot=live components locales=pt_BR.UTF-8 keyboard-layouts=br timezone=America/Sao_Paulo hostname=pires-recovery"

mkdir -p config/package-lists
mkdir -p config/includes.chroot/usr/local/bin
mkdir -p config/includes.chroot/etc/profile.d

# ---------------------------------------------------------
# Programas que vao dentro do Pires Recovery
# ---------------------------------------------------------
cat > config/package-lists/recovery.list.chroot <<'EOF'
dialog
sudo
xserver-xorg-core
xserver-xorg-input-libinput
xserver-xorg-video-all
xinit
x11-xserver-utils
x11-xkb-utils
openbox
xterm
python3
python3-tk
fonts-dejavu-core
less
nano
partclone
parted
gdisk
ntfs-3g
exfatprogs
dosfstools
btrfs-progs
xfsprogs
testdisk
smartmontools
efibootmgr
pciutils
usbutils
network-manager
wpasupplicant
w3m
firmware-iwlwifi
firmware-realtek
firmware-atheros
firmware-brcm80211
locales
console-setup
keyboard-configuration
EOF

# Mensagem de boas-vindas na tela de login
cat > config/includes.chroot/etc/issue <<'EOF'

  Pires Recovery  -  modo de resgate

EOF

# Abre a interface grafica sozinha no primeiro terminal (tty1).
# Se ela fechar ou falhar, cai no menu de texto (plano B).
cat > config/includes.chroot/etc/profile.d/pires-recovery.sh <<'EOF'
if [ "$(tty 2>/dev/null)" = "/dev/tty1" ] && [ -z "${PIRES_MENU_STARTED:-}" ]; then
  export PIRES_MENU_STARTED=1
  sudo xinit /usr/local/bin/pires-session -- :0 vt1 -nolisten tcp
  sudo /usr/local/bin/pires-recovery-text
fi
EOF

# ---------------------------------------------------------
# O MENU (estilo TWRP)
# ---------------------------------------------------------
cat > config/includes.chroot/usr/local/bin/pires-recovery-text <<'MENU_EOF'
#!/bin/bash
# Pires Recovery - menu de resgate em modo texto (plano B)

BT="Pires Recovery"
LIVEDEV=$(findmnt -no SOURCE /run/live/medium 2>/dev/null)

# ---------- funcoes de ajuda ----------
ask()   { dialog --backtitle "$BT" "$@" 3>&1 1>&2 2>&3; }
msg()   { dialog --backtitle "$BT" --msgbox "$1" 12 68; }
pause() { echo; read -rp "Aperte Enter para voltar ao menu..." _; }

confirm_sim() {
  local r
  r=$(ask --inputbox "$1\n\nPara continuar, digite SIM (em maiusculo):" 14 68) || return 1
  [ "$r" = "SIM" ]
}

pick_partition() {
  local items=() line desc
  while read -r line; do
    eval "$line"
    [ "$TYPE" = "part" ] || continue
    desc="$SIZE ${FSTYPE:-?} $LABEL"
    [ "$NAME" = "$LIVEDEV" ] && desc="$desc [PENDRIVE DE RESGATE]"
    items+=("$NAME" "$desc")
  done < <(lsblk -pPno NAME,SIZE,FSTYPE,LABEL,TYPE)
  if [ ${#items[@]} -eq 0 ]; then
    msg "Nao encontrei nenhuma particao."
    return 1
  fi
  ask --menu "$1" 22 76 12 "${items[@]}"
}

pick_disk() {
  local items=() line
  while read -r line; do
    eval "$line"
    [ "$TYPE" = "disk" ] || continue
    items+=("$NAME" "$SIZE $MODEL")
  done < <(lsblk -pPno NAME,SIZE,MODEL,TYPE)
  if [ ${#items[@]} -eq 0 ]; then
    msg "Nao encontrei nenhum disco."
    return 1
  fi
  ask --menu "$1" 18 76 8 "${items[@]}"
}

tool_for() {
  case "$1" in
    ntfs)            echo partclone.ntfs ;;
    ext2|ext3|ext4)  echo partclone.extfs ;;
    vfat)            echo partclone.vfat ;;
    exfat)           echo partclone.exfat ;;
    btrfs)           echo partclone.btrfs ;;
    xfs)             echo partclone.xfs ;;
    *)               return 1 ;;
  esac
}

# Abre o disco onde ficam os backups
mount_dest() {
  DEST_DEV=$(pick_partition "Em qual disco ficam os backups? (HD externo ou pendrive grande)") || return 1
  mkdir -p /mnt/destino
  umount /mnt/destino 2>/dev/null
  if ! mount "$DEST_DEV" /mnt/destino; then
    msg "Nao consegui abrir $DEST_DEV.\n\nSe for um disco do Windows, desligue o Windows por completo (nao reinicie) e tente de novo."
    return 1
  fi
}

# ---------- 1. Backup ----------
do_backup() {
  local SRC fs tool out
  SRC=$(pick_partition "Qual particao voce quer salvar (backup)?") || return
  fs=$(blkid -o value -s TYPE "$SRC")
  if ! tool=$(tool_for "$fs"); then
    msg "Ainda nao sei fazer backup desse tipo de particao (${fs:-desconhecido})."
    return
  fi
  mount_dest || return
  if [ "$DEST_DEV" = "$SRC" ]; then
    msg "A origem e o destino sao a mesma particao! Escolha outro disco para guardar o backup."
    umount /mnt/destino
    return
  fi
  out="/mnt/destino/$(basename "$SRC")-${fs}-$(date +%Y%m%d-%H%M).img.gz"
  clear
  echo ">> Salvando $SRC em $out"
  echo ">> Isso pode demorar. Nao tire nenhum disco ate terminar."
  echo
  if ( set -o pipefail; "$tool" -c -s "$SRC" -o - | gzip -1 > "$out" ); then
    sync
    echo; echo ">> PRONTO! Backup salvo."
  else
    rm -f "$out"
    echo; echo ">> DEU ERRO. Se for o Windows, desligue ele por completo (sem hibernar) e tente de novo."
  fi
  umount /mnt/destino
  pause
}

# ---------- 2. Restaurar ----------
do_restore() {
  local items=() f img name fs tool DST
  mount_dest || return
  for f in /mnt/destino/*.img.gz; do
    [ -e "$f" ] || continue
    items+=("$f" "$(du -h "$f" | cut -f1)")
  done
  if [ ${#items[@]} -eq 0 ]; then
    msg "Nao achei nenhum backup (*.img.gz) nesse disco."
    umount /mnt/destino
    return
  fi
  img=$(ask --menu "Qual backup voce quer restaurar?" 20 78 10 "${items[@]}") || { umount /mnt/destino; return; }
  name=$(basename "$img")
  IFS=- read -r _ fs _ <<< "$name"
  if ! tool=$(tool_for "$fs"); then
    msg "Nao entendi o tipo desse backup."
    umount /mnt/destino
    return
  fi
  DST=$(pick_partition "Em qual particao RESTAURAR? (tudo que estiver nela sera APAGADO)") || { umount /mnt/destino; return; }
  if [ "$DST" = "$DEST_DEV" ] || [ "$DST" = "$LIVEDEV" ]; then
    msg "Essa particao nao pode ser usada (e o disco dos backups ou o pendrive de resgate)."
    umount /mnt/destino
    return
  fi
  if ! confirm_sim "ATENCAO: vai APAGAR tudo em $DST e colocar o backup no lugar."; then
    umount /mnt/destino
    return
  fi
  umount "$DST" 2>/dev/null
  clear
  echo ">> Restaurando $name em $DST ..."
  echo
  if ( set -o pipefail; gzip -dc "$img" | "$tool" -r -s - -o "$DST" ); then
    sync
    echo; echo ">> PRONTO! Backup restaurado."
  else
    echo; echo ">> DEU ERRO na restauracao."
  fi
  umount /mnt/destino
  pause
}

# ---------- 3. Consertar o boot (GRUB) ----------
do_fix_boot() {
  local ROOT EFI DISK=""
  ROOT=$(pick_partition "Qual particao tem o Linux instalado (Pires/Ubuntu)? A principal, onde fica o /") || return
  umount -Rl /mnt/alvo 2>/dev/null
  mkdir -p /mnt/alvo
  if ! mount "$ROOT" /mnt/alvo; then
    msg "Nao consegui abrir $ROOT."
    return
  fi
  if [ ! -f /mnt/alvo/etc/default/grub ]; then
    msg "Nao achei o GRUB nessa particao. Tem certeza que e a do Linux?"
    umount -Rl /mnt/alvo
    return
  fi
  if [ -d /sys/firmware/efi ]; then
    EFI=$(pick_partition "Qual e a particao EFI? (tipo vfat, pequena, de uns 100 a 500 MB)") || { umount -Rl /mnt/alvo; return; }
    mkdir -p /mnt/alvo/boot/efi
    mount "$EFI" /mnt/alvo/boot/efi || { msg "Nao consegui abrir a EFI."; umount -Rl /mnt/alvo; return; }
  else
    DISK=$(pick_disk "Em qual DISCO instalar o GRUB? (o disco inteiro, onde o PC liga)") || { umount -Rl /mnt/alvo; return; }
  fi
  dialog --backtitle "$BT" --yesno "Vou reinstalar o GRUB (o menu que deixa escolher Windows ou Pires) e ligar a deteccao do Windows.\n\nContinuar?" 11 66 || { umount -Rl /mnt/alvo; return; }

  for d in dev proc sys run; do
    mount --rbind "/$d" "/mnt/alvo/$d"
  done

  cat > /mnt/alvo/tmp/pires-fix.sh <<'INNER_EOF'
#!/bin/bash
set -e
sed -i '/^#\?GRUB_DISABLE_OS_PROBER/d' /etc/default/grub
echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
if [ -n "$PIRES_EFI" ]; then
  ID=grub
  [ -d /boot/efi/EFI/ubuntu ] && ID=ubuntu
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="$ID" --recheck
else
  grub-install --recheck "$PIRES_DISK"
fi
update-grub
INNER_EOF
  chmod +x /mnt/alvo/tmp/pires-fix.sh

  clear
  echo ">> Reinstalando o GRUB..."
  echo
  if chroot /mnt/alvo env PIRES_EFI="$([ -d /sys/firmware/efi ] && echo 1)" PIRES_DISK="$DISK" bash /tmp/pires-fix.sh; then
    echo; echo ">> PRONTO! GRUB reinstalado. Procure por 'Windows' na lista acima."
  else
    echo; echo ">> DEU ERRO. Copie as ultimas linhas acima para pedir ajuda."
  fi
  [ -d /sys/firmware/efi ] && { echo; efibootmgr -v 2>/dev/null | head -20; }
  rm -f /mnt/alvo/tmp/pires-fix.sh
  umount -Rl /mnt/alvo 2>/dev/null
  pause
}

# ---------- 4. Particoes ----------
do_partitions() {
  local DISK
  DISK=$(pick_disk "Qual disco voce quer ver/editar?") || return
  msg "Vai abrir o cfdisk.\n\nCUIDADO: mudar particoes pode apagar dados. So escreva (Write) se tiver certeza. Pode sair com Quit sem mudar nada."
  cfdisk "$DISK"
}

# ---------- 5. Recuperar arquivos apagados ----------
do_undelete() {
  local c
  c=$(ask --menu "Recuperar arquivos apagados" 14 70 3 \
    1 "PhotoRec - acha fotos e arquivos apagados" \
    2 "TestDisk - repara particoes perdidas") || return
  clear
  case "$c" in
    1) photorec ;;
    2) testdisk ;;
  esac
}

# ---------- 6. Saude do disco ----------
do_smart() {
  local DISK
  DISK=$(pick_disk "Qual disco voce quer testar?") || return
  smartctl -a "$DISK" | less
}

# ---------- menu principal ----------
while true; do
  c=$(ask --clear --title " Pires Recovery " --menu "O que voce quer fazer?" 23 72 13 \
    1 "Backup de uma particao" \
    2 "Restaurar um backup" \
    3 "Consertar o boot (GRUB / dual boot)" \
    4 "Particoes (cfdisk)" \
    5 "Recuperar arquivos apagados" \
    6 "Saude do disco (SMART)" \
    7 "Rede / Wi-Fi" \
    8 "Navegador de texto (w3m)" \
    9 "Abrir um terminal" \
    R "Reiniciar" \
    D "Desligar" \
    S "Sair do menu (ficar no terminal)") || break
  case "$c" in
    1) do_backup ;;
    2) do_restore ;;
    3) do_fix_boot ;;
    4) do_partitions ;;
    5) do_undelete ;;
    6) do_smart ;;
    7) nmtui ;;
    8) w3m https://www.google.com ;;
    9) clear; echo "Digite 'exit' para voltar ao menu."; bash ;;
    R) clear; reboot ;;
    D) clear; poweroff ;;
    S) break ;;
  esac
done
clear
echo "Pires Recovery - digite 'sudo pires-recovery-text' para abrir o menu de novo."
MENU_EOF
chmod +x config/includes.chroot/usr/local/bin/pires-recovery-text


# ---------------------------------------------------------
# INTERFACE GRAFICA (estilo TWRP) + sessao do X
# ---------------------------------------------------------
cat > config/includes.chroot/usr/local/bin/pires-recovery-gui <<'PY_EOF'
#!/usr/bin/env python3
# Pires Recovery - interface grafica (estilo TWRP: azul, botoes grandes,
# "arraste para confirmar"). Roda dentro do Xorg + Openbox no pendrive de resgate.
import glob
import json
import os
import queue
import re
import subprocess
import threading
import time
import tkinter as tk

DEMO = os.environ.get("PIRES_DEMO") == "1"   # modo de teste (nao mexe em disco nenhum)

# ---------------- cores (tema azul) ----------------
BG = "#0a1929"
PANEL = "#0f2238"
CARD = "#15304e"
CARD_HI = "#1d4268"
ACCENT = "#1e88e5"
ACCENT_HI = "#4fa8f5"
ACCENT_DK = "#155fa0"
TEXT = "#eaf3fc"
MUTED = "#8fa9c6"
DANGER = "#ef5350"
DANGER_DK = "#a73330"
OKC = "#4fd8a8"
FONT = "DejaVu Sans"
MONO = "DejaVu Sans Mono"

SC = 1.0
SUPPORTED = {"ntfs", "ext2", "ext3", "ext4", "vfat", "exfat", "btrfs", "xfs"}
GiB = 1024 ** 3
MiB = 1024 ** 2


def S(n):
    return max(1, int(round(n * SC)))


def F(px, bold=False, mono=False):
    return (MONO if mono else FONT, -S(px), "bold" if bold else "normal")


def human(n):
    n = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.1f} {unit}"
        n /= 1024


def rrect(c, x1, y1, x2, y2, r, **kw):
    import math
    r = max(1, min(r, (x2 - x1) / 2, (y2 - y1) / 2))
    pts = []
    for cx, cy, a0 in ((x2 - r, y1 + r, -90), (x2 - r, y2 - r, 0), (x1 + r, y2 - r, 90), (x1 + r, y1 + r, 180)):
        for i in range(0, 10):
            a = math.radians(a0 + i * 10)
            pts += [cx + r * math.cos(a), cy + r * math.sin(a)]
    return c.create_polygon(pts, **kw)


# =====================================================================
#  Widgets
# =====================================================================
class RoundButton(tk.Canvas):
    def __init__(self, master, text, command, sub="", w=300, h=120, color=ACCENT,
                 hover=ACCENT_HI, fg=TEXT, size=26, align="center", enabled=True):
        super().__init__(master, width=w, height=h, bg=master["bg"], highlightthickness=0, bd=0)
        self.text, self.sub, self.command = text, sub, command
        self.w, self.h = w, h
        self.color, self.hover, self.fg = color, hover, fg
        self.size, self.align, self.enabled = size, align, enabled
        self.state = "normal"
        self.draw()
        self.bind("<Enter>", lambda e: self._set("hover"))
        self.bind("<Leave>", lambda e: self._set("normal"))
        self.bind("<ButtonPress-1>", lambda e: self._set("press"))
        self.bind("<ButtonRelease-1>", self._release)

    def set_enabled(self, value):
        self.enabled = value
        self.draw()

    def _set(self, st):
        self.state = st
        self.draw()

    def _release(self, e):
        inside = 0 <= e.x <= self.w and 0 <= e.y <= self.h
        self._set("hover" if inside else "normal")
        if inside and self.enabled and self.command:
            self.command()

    def draw(self):
        self.delete("all")
        if not self.enabled:
            fill, fg, sub_fg = PANEL, "#3d5775", "#3d5775"
        else:
            fill = {"normal": self.color, "hover": self.hover, "press": ACCENT_DK}[self.state]
            fg, sub_fg = self.fg, "#d3e6f9"
        rrect(self, 2, 2, self.w - 2, self.h - 2, S(18), fill=fill, outline="")
        if self.align == "left":
            x, anchor = S(26), "w"
        else:
            x, anchor = self.w // 2, "center"
        wrap = self.w - S(52)
        if self.sub:
            self.create_text(x, self.h * 0.38, text=self.text, fill=fg, anchor=anchor,
                             font=F(self.size, True), width=wrap)
            self.create_text(x, self.h * 0.72, text=self.sub, fill=sub_fg, anchor=anchor,
                             font=F(max(14, self.size - 7)), width=wrap)
        else:
            self.create_text(x, self.h / 2, text=self.text, fill=fg, anchor=anchor,
                             font=F(self.size, True), width=wrap)


class SwipeSlider(tk.Canvas):
    """Controle 'arraste para confirmar' (igual ao do TWRP)."""

    def __init__(self, master, text, command, w=900, h=90, color=ACCENT):
        super().__init__(master, width=w, height=h, bg=master["bg"], highlightthickness=0, bd=0)
        self.text, self.command, self.w, self.h = text, command, w, h
        self.color = color
        self.dark = DANGER_DK if color == DANGER else ACCENT_DK
        self.pad = S(7)
        self.kw = int(h * 1.35)
        self.min = self.pad
        self.max = w - self.pad - self.kw
        self.x = self.min
        self.dragging = False
        self.done = False
        self.off = 0
        self.draw()
        self.bind("<ButtonPress-1>", self.press)
        self.bind("<B1-Motion>", self.motion)
        self.bind("<ButtonRelease-1>", self.release)

    def draw(self):
        self.delete("all")
        rrect(self, 2, 2, self.w - 2, self.h - 2, self.h // 2, fill=PANEL, outline=self.color, width=2)
        if self.x > self.min:
            rrect(self, 4, 4, self.x + self.kw - 2, self.h - 4, self.h // 2 - 2, fill=self.dark, outline="")
        if not self.done:
            self.create_text(self.w - S(60), self.h / 2, text="\u203a \u203a \u203a", fill=self.color, font=F(30, True))
        label = "Confirmado!" if self.done else self.text
        self.create_text(self.w / 2 + self.kw / 2 - S(30), self.h / 2, text=label, fill=TEXT, font=F(24, True))
        knob_fill = ACCENT_HI if self.color != DANGER else "#ff7a77"
        rrect(self, self.x, self.pad, self.x + self.kw, self.h - self.pad, (self.h - 2 * self.pad) // 2,
              fill=knob_fill, outline="")
        self.create_text(self.x + self.kw / 2, self.h / 2 - S(2), text="\u00bb\u00bb", fill="white", font=F(34, True))

    def press(self, e):
        if self.done:
            return
        if self.x <= e.x <= self.x + self.kw:
            self.dragging = True
            self.off = e.x - self.x

    def motion(self, e):
        if not self.dragging or self.done:
            return
        self.x = min(self.max, max(self.min, e.x - self.off))
        self.draw()

    def release(self, e):
        if not self.dragging or self.done:
            return
        self.dragging = False
        if self.x >= self.min + (self.max - self.min) * 0.9:
            self.x = self.max
            self.done = True
            self.draw()
            self.after(250, self.command)
        else:
            self._back()

    def _back(self):
        if self.x - self.min > 2:
            self.x = self.min + (self.x - self.min) * 0.7
            self.draw()
            self.after(16, self._back)
        else:
            self.x = self.min
            self.draw()


class ListPicker(tk.Frame):
    """Lista de cartoes clicaveis (com rolagem pelo mouse/touchpad)."""

    def __init__(self, master, items, on_pick, width):
        super().__init__(master, bg=BG)
        self.canvas = tk.Canvas(self, bg=BG, highlightthickness=0, bd=0)
        self.canvas.pack(fill="both", expand=True)
        self.inner = tk.Frame(self.canvas, bg=BG)
        self.win = self.canvas.create_window(0, 0, window=self.inner, anchor="nw")
        self.inner.bind("<Configure>", lambda e: self.canvas.configure(scrollregion=self.canvas.bbox("all")))
        if not items:
            tk.Label(self.inner, text="Nada encontrado.", bg=BG, fg=MUTED, font=F(20)).pack(pady=S(30))
        for title, sub, value, enabled in items:
            btn = RoundButton(self.inner, title, (lambda v=value: on_pick(v)), sub=sub, w=width,
                              h=S(86), color=CARD, hover=CARD_HI, size=24, align="left", enabled=enabled)
            btn.pack(pady=S(5))
        for seq in ("<MouseWheel>", "<Button-4>", "<Button-5>"):
            self.canvas.bind_all(seq, self._wheel)

    def _wheel(self, e):
        if e.num == 4 or getattr(e, "delta", 0) > 0:
            self.canvas.yview_scroll(-2, "units")
        elif e.num == 5 or getattr(e, "delta", 0) < 0:
            self.canvas.yview_scroll(2, "units")

    def destroy(self):
        for seq in ("<MouseWheel>", "<Button-4>", "<Button-5>"):
            try:
                self.canvas.unbind_all(seq)
            except tk.TclError:
                pass
        super().destroy()


# =====================================================================
#  Sistema (discos)
# =====================================================================
DEMO_PARTS = [
    {"name": "/dev/sda1", "size": 523 * MiB, "fstype": "vfat", "label": "EFI", "pkname": "/dev/sda"},
    {"name": "/dev/sda2", "size": 260 * GiB, "fstype": "ntfs", "label": "Windows", "pkname": "/dev/sda"},
    {"name": "/dev/sda5", "size": 40 * GiB, "fstype": "ext4", "label": "Pires", "pkname": "/dev/sda"},
    {"name": "/dev/sdb1", "size": 931 * GiB, "fstype": "exfat", "label": "MEU HD", "pkname": "/dev/sdb"},
    {"name": "/dev/sdc1", "size": 1 * GiB, "fstype": "iso9660", "label": "PIRES_RECOVERY", "pkname": "/dev/sdc"},
]
DEMO_DISKS = [
    {"name": "/dev/sda", "size": 465 * GiB, "model": "SSD interno"},
    {"name": "/dev/sdb", "size": 931 * GiB, "model": "HD externo"},
]


def sh(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout.strip()
    except Exception:
        return ""


def get_parts_disks():
    if DEMO:
        return DEMO_PARTS, DEMO_DISKS
    try:
        data = json.loads(sh(["lsblk", "-J", "-b", "-p", "-o", "NAME,SIZE,FSTYPE,LABEL,TYPE,MODEL,PKNAME"]))
    except Exception:
        return [], []
    parts, disks = [], []

    def walk(devs):
        for d in devs:
            t = d.get("type")
            if t == "disk":
                disks.append({"name": d["name"], "size": int(d.get("size") or 0), "model": d.get("model") or ""})
            elif t == "part":
                parts.append({"name": d["name"], "size": int(d.get("size") or 0), "fstype": d.get("fstype") or "",
                              "label": d.get("label") or "", "pkname": d.get("pkname") or ""})
            walk(d.get("children") or [])

    walk(data.get("blockdevices") or [])
    return parts, disks


def live_disk():
    if DEMO:
        return "/dev/sdc"
    src = sh(["findmnt", "-no", "SOURCE", "/run/live/medium"])
    if not src:
        return ""
    pk = sh(["lsblk", "-no", "PKNAME", "-p", src]).splitlines()
    return pk[0].strip() if pk and pk[0].strip() else src


def guess(p):
    fs, size = p["fstype"], p["size"]
    if fs == "ntfs":
        return "provavelmente Windows"
    if fs == "vfat" and size < 1 * GiB:
        return "provavelmente EFI (boot)"
    if fs in ("ext4", "btrfs", "xfs"):
        return "provavelmente Linux"
    if fs == "swap":
        return "memória swap"
    return ""


# =====================================================================
#  Aplicativo
# =====================================================================
class App(tk.Tk):
    def __init__(self):
        super().__init__()
        global SC
        self.sw, self.sh_ = self.winfo_screenwidth(), self.winfo_screenheight()
        SC = min(self.sw / 1366.0, self.sh_ / 768.0)
        self.title("Pires Recovery")
        self.configure(bg=BG)
        if DEMO:
            self.sw, self.sh_ = 1366, 768
            SC = 1.0
            self.geometry("1366x768+0+0")
        else:
            self.geometry(f"{self.sw}x{self.sh_}+0+0")
            self.attributes("-fullscreen", True)
            self.config(cursor="arrow")
        self.cw = self.sw - 2 * S(44)
        self.busy = False
        self.back_fn = None
        self.q = None

        self._build_header()
        self._build_footer()
        self.body = tk.Frame(self, bg=BG)
        self.body.pack(fill="both", expand=True, padx=S(44), pady=(S(8), 0))
        self.home()
        self._tick()

    # ---------- moldura ----------
    def _build_header(self):
        h = S(76)
        self.hdr = tk.Canvas(self, width=self.sw, height=h, bg=PANEL, highlightthickness=0, bd=0)
        self.hdr.pack(fill="x")
        cx, cy, r = S(56), h // 2, S(23)
        self.hdr.create_oval(cx - r, cy - r, cx + r, cy + r, outline=ACCENT_HI, width=S(4))
        self.hdr.create_text(cx, cy, text="P", fill=TEXT, font=F(26, True))
        self.hdr.create_text(S(98), cy - S(8), text="PIRES RECOVERY", fill=TEXT, font=F(26, True), anchor="w")
        self.hdr.create_text(S(98), cy + S(18), text="modo de resgate", fill=MUTED, font=F(14), anchor="w")
        self.clock = self.hdr.create_text(self.sw - S(44), cy, text="", fill=MUTED, font=F(20), anchor="e")
        self.hdr.create_line(0, h - 2, self.sw, h - 2, fill=ACCENT, width=2)

    def _build_footer(self):
        self.ftr = tk.Frame(self, bg=PANEL)
        self.ftr.pack(side="bottom", fill="x")
        inner = tk.Frame(self.ftr, bg=PANEL)
        inner.pack(fill="x", padx=S(44), pady=S(10))
        self.btn_back = RoundButton(inner, "\u2039  Voltar", self._do_back, w=S(210), h=S(58), size=22,
                                    color=CARD, hover=CARD_HI)
        self.btn_back.pack(side="left")
        self.btn_home = RoundButton(inner, "Início", self._do_home, w=S(210), h=S(58), size=22,
                                    color=CARD, hover=CARD_HI)
        self.btn_home.pack(side="right")

    def _tick(self):
        self.hdr.itemconfigure(self.clock, text=time.strftime("%H:%M"))
        self.after(1000, self._tick)

    def _do_back(self):
        if self.back_fn and not self.busy:
            self.back_fn()

    def _do_home(self):
        if not self.busy:
            self.home()

    def set_back(self, fn):
        self.back_fn = fn
        self.btn_back.set_enabled(fn is not None and not self.busy)
        self.btn_home.set_enabled(not self.busy)

    def clear(self):
        for w in self.body.winfo_children():
            w.destroy()

    def heading(self, text, sub=None):
        t = tk.Label(self.body, text=text, bg=BG, fg=TEXT, font=F(34, True), anchor="w")
        t.pack(fill="x", pady=(S(8), 0))
        sl = tk.Label(self.body, text=sub or "", bg=BG, fg=MUTED, font=F(18), anchor="w", justify="left",
                      wraplength=self.cw)
        if sub:
            sl.pack(fill="x", pady=(0, S(10)))
        return t, sl

    # ---------- telas genericas ----------
    def pick(self, title, sub, items, on_pick, back):
        self.clear()
        self.set_back(back)
        self.heading(title, sub)
        ListPicker(self.body, items, on_pick, self.cw - S(10)).pack(fill="both", expand=True)

    def confirm(self, title, rows, on_confirm, back, note=None, danger=False, label="Arraste para confirmar"):
        self.clear()
        self.set_back(back)
        self.heading(title)
        card = tk.Frame(self.body, bg=CARD)
        card.pack(fill="x", pady=S(6))
        for lab, val in rows:
            line = tk.Frame(card, bg=CARD)
            line.pack(fill="x", padx=S(26), pady=S(7))
            tk.Label(line, text=lab, bg=CARD, fg=MUTED, font=F(20), width=14, anchor="w").pack(side="left")
            tk.Label(line, text=val, bg=CARD, fg=TEXT, font=F(22, True), anchor="w", justify="left",
                     wraplength=self.cw - S(300)).pack(side="left", fill="x")
        if note:
            tk.Label(self.body, text=note, bg=BG, fg=DANGER if danger else MUTED, font=F(20, danger),
                     justify="left", anchor="w", wraplength=self.cw).pack(fill="x", pady=(S(14), 0))
        slider = SwipeSlider(self.body, label, on_confirm, w=min(self.cw, S(980)), h=S(92),
                             color=DANGER if danger else ACCENT)
        slider.pack(side="bottom", pady=(0, S(18)))

    def message(self, title, text, ok=False):
        self.clear()
        self.set_back(None)
        self.heading(title)
        card = tk.Frame(self.body, bg=CARD)
        card.pack(fill="x", pady=S(10))
        tk.Label(card, text=text, bg=CARD, fg=OKC if ok else TEXT, font=F(22), justify="left", anchor="w",
                 wraplength=self.cw - S(60)).pack(fill="x", padx=S(30), pady=S(26))
        RoundButton(self.body, "OK", self.home, w=S(240), h=S(70), size=26).pack(pady=S(14))

    # ---------- executar comandos ----------
    def run(self, title, cmd, ok_text="Tudo certo!", err_text="Deu erro. Veja as mensagens acima."):
        self.busy = True
        self.clear()
        self.set_back(None)
        self.run_title, self.run_sub = self.heading(title, "Não desligue o computador nem tire nenhum disco até terminar.")
        self.finish_box = tk.Frame(self.body, bg=BG)
        self.finish_box.pack(side="bottom", fill="x", pady=(0, S(10)))
        self.status = tk.Label(self.body, text="Começando...", bg=BG, fg=ACCENT_HI, font=F(20), anchor="w")
        self.status.pack(fill="x", pady=(S(4), S(6)))
        self.bar = tk.Canvas(self.body, height=S(26), bg=BG, highlightthickness=0, bd=0)
        self.bar.pack(fill="x")
        self.frac = 0.0
        self.indeterminate = True
        self.log = tk.Text(self.body, bg=PANEL, fg=TEXT, font=F(15, mono=True), bd=0, highlightthickness=0,
                           wrap="word", state="disabled", padx=S(14), pady=S(10), height=6)
        self.log.pack(fill="both", expand=True, pady=S(10))
        self.ok_text, self.err_text = ok_text, err_text
        self.q = queue.Queue()
        if DEMO:
            cmd = ["bash", "-c",
                   'echo "Iniciando (modo de teste)..."; for i in $(seq 1 100); do '
                   'printf "Elapsed: 00:00:%02d, Remaining: 00:00:%02d, Completed: %d.00%%\\r" $i $((100-i)) $i >&2; '
                   'sleep 0.025; done; echo; echo "Tudo copiado."']
        threading.Thread(target=self._reader, args=(cmd,), daemon=True).start()
        self.after(80, self._poll)
        self._anim()

    def _reader(self, cmd):
        try:
            p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        except Exception as e:
            self.q.put(("line", f"Erro ao iniciar: {e}"))
            self.q.put(("done", 1))
            return
        buf = b""
        while True:
            chunk = os.read(p.stdout.fileno(), 4096)
            if not chunk:
                break
            buf += chunk
            while True:
                m = re.search(rb"[\r\n]", buf)
                if not m:
                    break
                seg, sep = buf[:m.start()], buf[m.start():m.end()]
                buf = buf[m.end():]
                text = seg.decode("utf-8", "replace").strip()
                if not text:
                    continue
                pm = re.search(r"Completed:\s*([\d.]+)%", text)
                if pm:
                    self.q.put(("prog", float(pm.group(1)) / 100.0))
                    t2 = re.sub(r"\s+", " ", text).replace("Elapsed", "Tempo").replace("Remaining", "Falta") \
                        .replace("Completed", "Completo").replace("Rate", "Velocidade")
                    self.q.put(("status", t2))
                elif sep == b"\r":
                    self.q.put(("status", text))
                else:
                    self.q.put(("line", text))
        p.wait()
        self.q.put(("done", p.returncode))

    def _poll(self):
        try:
            while True:
                kind, val = self.q.get_nowait()
                if kind == "line":
                    self.log.configure(state="normal")
                    self.log.insert("end", val + "\n")
                    self.log.see("end")
                    self.log.configure(state="disabled")
                elif kind == "status":
                    self.status.configure(text=val[:110])
                elif kind == "prog":
                    self.indeterminate = False
                    self.frac = val
                    self._draw_bar()
                elif kind == "done":
                    self._finished(val)
                    return
        except queue.Empty:
            pass
        self.after(80, self._poll)

    def _anim(self):
        if not self.busy:
            return
        if self.indeterminate:
            self._draw_bar()
        self.after(60, self._anim)

    def _draw_bar(self):
        if not self.bar.winfo_exists():
            return
        self.bar.delete("all")
        w = self.bar.winfo_width() or self.cw
        h = S(26)
        rrect(self.bar, 1, 2, w - 1, h - 2, h // 2, fill=PANEL, outline="")
        if self.indeterminate:
            t = (time.time() * 0.8) % 1.0
            seg = w * 0.25
            x1 = (w + seg) * t - seg
            x1, x2 = max(6, x1), min(w - 6, x1 + seg)
            if x2 > x1:
                rrect(self.bar, x1, 4, x2, h - 4, (h - 8) // 2, fill=ACCENT, outline="")
        else:
            x2 = max(S(30), (w - 12) * self.frac)
            rrect(self.bar, 6, 4, x2, h - 4, (h - 8) // 2, fill=ACCENT, outline="")

    def _finished(self, rc):
        self.busy = False
        self.umount_dest()
        self.indeterminate = False
        self.frac = 1.0 if rc == 0 else self.frac
        self._draw_bar()
        good = rc == 0
        self.status.configure(text=self.ok_text if good else self.err_text, fg=OKC if good else DANGER)
        self.run_title.configure(text="Pronto!" if good else "Algo deu errado")
        self.run_sub.configure(text="")
        RoundButton(self.finish_box, "Concluir", self.home, w=S(260), h=S(68), size=26,
                    color=ACCENT if good else DANGER_DK, hover=ACCENT_HI if good else DANGER).pack(side="right")
        self.set_back(None)

    def term(self, cmd):
        if DEMO:
            self.message("Terminal (teste)", "No pendrive de verdade abriria: " + " ".join(cmd))
            return
        subprocess.run(["xterm", "-maximized", "-fa", MONO, "-fs", "14", "-bg", "#05101c", "-fg", "#eaf3fc",
                        "-e"] + cmd)

    # ---------- montagem do disco de backups ----------
    def mount_dest(self, dev):
        if DEMO:
            return None
        self.umount_dest()
        os.makedirs("/mnt/destino", exist_ok=True)
        r = subprocess.run(["mount", dev, "/mnt/destino"], capture_output=True, text=True)
        if r.returncode != 0:
            return ("Não consegui abrir " + dev + ".\n\nSe for um disco do Windows, desligue o Windows por "
                    "completo (sem hibernar nem reiniciar) e tente de novo.\n\n" + r.stderr.strip())
        return None

    def umount_dest(self):
        if not DEMO:
            subprocess.run(["umount", "/mnt/destino"], capture_output=True)

    # ---------- listas ----------
    def part_items(self, exclude=(), need_supported=False):
        parts, _ = get_parts_disks()
        ld = live_disk()
        items = []
        for p in parts:
            name, fs = p["name"], p["fstype"]
            if name in exclude:
                continue
            title = f"{name}    \u2022    {human(p['size'])}"
            bits = [fs if fs else "sem sistema de arquivos"]
            if p["label"]:
                bits.append("\u201c" + p["label"] + "\u201d")
            g = guess(p)
            if g:
                bits.append(g)
            enabled = True
            if ld and (p["pkname"] == ld or name == ld):
                bits = ["PENDRIVE DE RESGATE \u2014 não use este"]
                enabled = False
            elif need_supported and fs not in SUPPORTED:
                bits.append("(tipo ainda não suportado)")
                enabled = False
            items.append((title, "   \u00b7   ".join(bits), name, enabled))
        return items

    def disk_items(self):
        _, disks = get_parts_disks()
        ld = live_disk()
        items = []
        for d in disks:
            if d["name"] == ld:
                items.append((d["name"] + "    \u2022    " + human(d["size"]), "PENDRIVE DE RESGATE \u2014 não use este",
                              d["name"], False))
            else:
                items.append((d["name"] + "    \u2022    " + human(d["size"]), d["model"] or "disco", d["name"], True))
        return items

    # =================================================================
    #  Telas
    # =================================================================
    def home(self):
        if self.busy:
            return
        self.umount_dest()
        self.clear()
        self.set_back(None)
        self.heading("O que você quer fazer?")
        grid = tk.Frame(self.body, bg=BG)
        grid.pack(expand=True)
        items = [
            ("Backup", "Salvar uma partição", self.flow_backup),
            ("Restaurar", "Voltar um backup", self.flow_restore),
            ("Consertar boot", "GRUB e dual boot", self.flow_fixboot),
            ("Partições", "Ver e editar discos", self.flow_parts),
            ("Recuperar arquivos", "Fotos e arquivos apagados", self.flow_undelete),
            ("Saúde do disco", "Teste SMART", self.flow_smart),
            ("Wi-Fi", "Conectar na internet", lambda: self.term(["nmtui"])),
            ("Terminal", "Linha de comando", lambda: self.term(["bash", "-l"])),
            ("Energia", "Reiniciar ou desligar", self.flow_power),
        ]
        gap = S(12)
        bw = (self.cw - 6 * gap) // 3
        bh = S(124)
        for i, (t, s, cmd) in enumerate(items):
            RoundButton(grid, t, cmd, sub=s, w=bw, h=bh, size=28).grid(row=i // 3, column=i % 3, padx=gap, pady=gap)

    # ----- backup -----
    def flow_backup(self):
        self.pick("Backup \u2014 o que salvar?", "Escolha a partição que você quer copiar para um arquivo de backup.",
                  self.part_items(need_supported=True), self.backup_dest, self.home)

    def backup_dest(self, src):
        self.pick("Backup \u2014 onde guardar?", "Escolha o HD externo ou pendrive grande onde o backup vai ficar.",
                  self.part_items(exclude=(src,)), lambda d: self.backup_confirm(src, d), self.flow_backup)

    def backup_confirm(self, src, dest):
        err = self.mount_dest(dest)
        if err:
            return self.message("Não deu pra abrir o disco", err)
        self.confirm("Pronto pra começar o backup",
                     [("Salvar:", src), ("Guardar em:", dest)],
                     lambda: self.run("Fazendo backup...", ["/usr/local/bin/pires-backup", src],
                                      "Backup salvo com sucesso!"),
                     lambda: self.backup_dest(src),
                     note="Isso pode demorar. O backup guarda só o espaço usado, e fica comprimido.")

    # ----- restaurar -----
    def flow_restore(self):
        self.pick("Restaurar \u2014 onde estão os backups?", "Escolha o disco onde você guardou os backups.",
                  self.part_items(), self.restore_images, self.home)

    def restore_images(self, dev):
        err = self.mount_dest(dev)
        if err:
            return self.message("Não deu pra abrir o disco", err)
        if DEMO:
            imgs = ["/mnt/destino/sda2-ntfs-20261210-1030.img.gz", "/mnt/destino/sda5-ext4-20261208-2015.img.gz"]
            size = lambda f: 18 * GiB
        else:
            imgs = sorted(glob.glob("/mnt/destino/*.img.gz"))
            size = os.path.getsize
        if not imgs:
            return self.message("Nenhum backup aqui", "Não achei arquivos de backup (*.img.gz) nesse disco.")
        items = [(os.path.basename(i), human(size(i)), i, True) for i in imgs]
        self.pick("Restaurar \u2014 qual backup?", "Escolha o backup que você quer colocar de volta.",
                  items, lambda i: self.restore_target(dev, i), self.flow_restore)

    def restore_target(self, dev, img):
        self.pick("Restaurar \u2014 em qual partição?", "ATENÇÃO: tudo que estiver na partição escolhida será apagado.",
                  self.part_items(exclude=(dev,)), lambda d: self.restore_confirm(dev, img, d),
                  lambda: self.restore_images(dev))

    def restore_confirm(self, dev, img, dst):
        self.confirm("Restaurar backup",
                     [("Backup:", os.path.basename(img)), ("Colocar em:", dst)],
                     lambda: self.run("Restaurando...", ["/usr/local/bin/pires-restore", img, dst],
                                      "Backup restaurado com sucesso!"),
                     lambda: self.restore_target(dev, img),
                     note="CUIDADO: tudo em " + dst + " será APAGADO e trocado pelo backup.",
                     danger=True, label="Arraste para apagar e restaurar")

    # ----- consertar boot -----
    def flow_fixboot(self):
        self.pick("Consertar boot \u2014 onde está o Linux?",
                  "Escolha a partição principal do Pires ou Ubuntu (onde fica o sistema).",
                  self.part_items(), self.fix_next, self.home)

    def fix_next(self, root):
        if DEMO or os.path.isdir("/sys/firmware/efi"):
            self.pick("Consertar boot \u2014 qual é a partição EFI?",
                      "É a pequena, do tipo vfat (uns 100 a 500 MB), onde ficam os arquivos de boot.",
                      self.part_items(exclude=(root,)), lambda e: self.fix_confirm(root, e, ""),
                      self.flow_fixboot)
        else:
            self.pick("Consertar boot \u2014 em qual disco?", "Escolha o disco inteiro onde o PC liga.",
                      self.disk_items(), lambda d: self.fix_confirm(root, "", d), self.flow_fixboot)

    def fix_confirm(self, root, efi, disk):
        rows = [("Linux em:", root)]
        rows.append(("Partição EFI:", efi) if efi else ("Disco:", disk))
        self.confirm("Reinstalar o GRUB", rows,
                     lambda: self.run("Consertando o boot...", ["/usr/local/bin/pires-fixboot", root, efi, disk],
                                      "Boot consertado! Pode reiniciar."),
                     lambda: self.fix_next(root),
                     note="Isso reinstala o menu de boot e liga a detecção do Windows (dual boot).")

    # ----- particoes -----
    def flow_parts(self):
        self.pick("Partições \u2014 qual disco?", "Abre o editor cfdisk para ver ou mudar as partições.",
                  self.disk_items(), self.parts_confirm, self.home)

    def parts_confirm(self, disk):
        def go():
            self.term(["cfdisk", disk])
            self.home()
        self.confirm("Editor de partições", [("Disco:", disk)], go, self.flow_parts,
                     note="CUIDADO: mudar partições pode apagar dados. Só escolha Write se tiver certeza.",
                     danger=True, label="Arraste para abrir o editor")

    # ----- recuperar arquivos -----
    def flow_undelete(self):
        items = [("PhotoRec", "Acha fotos e arquivos apagados", "photorec", True),
                 ("TestDisk", "Repara partições perdidas", "testdisk", True)]
        self.pick("Recuperar arquivos", "Escolha a ferramenta. Elas abrem em uma janela de texto.",
                  items, lambda c: (self.term([c]), self.home()), self.home)

    # ----- saude do disco -----
    def flow_smart(self):
        self.pick("Saúde do disco \u2014 qual disco?", "Mostra se o disco está saudável (teste SMART).",
                  self.disk_items(), lambda d: self.run("Testando " + d, ["smartctl", "-H", "-A", d],
                                                         "Teste terminado.", "O teste não pôde ser feito."),
                  self.home)

    # ----- energia -----
    def flow_power(self):
        items = [("Reiniciar", "Reinicia o computador", "reboot", True),
                 ("Desligar", "Desliga o computador", "poweroff", True),
                 ("Modo texto", "Sai desta tela e abre o menu simples", "text", True)]
        self.pick("Energia", "", items, self.power_confirm, self.home)

    def power_confirm(self, what):
        if what == "text":
            self.destroy()
            return
        nome = "Reiniciar" if what == "reboot" else "Desligar"

        def go():
            if not DEMO:
                subprocess.Popen([what])
            else:
                self.message("Teste", "Aqui o computador iria: " + nome)
        self.confirm(nome, [("Ação:", nome)], go, self.flow_power,
                     note="Lembre de tirar o pendrive quando o computador reiniciar.")


if __name__ == "__main__":
    App().mainloop()
PY_EOF
chmod +x config/includes.chroot/usr/local/bin/pires-recovery-gui

cat > config/includes.chroot/usr/local/bin/pires-session <<'SESSION_EOF'
#!/bin/bash
xset s off -dpms 2>/dev/null
xsetroot -solid "#0a1929" 2>/dev/null
setxkbmap -layout br 2>/dev/null
openbox >/dev/null 2>&1 &
sleep 1
exec python3 /usr/local/bin/pires-recovery-gui
SESSION_EOF
chmod +x config/includes.chroot/usr/local/bin/pires-session

# Touchpad: tocar na tela do touchpad conta como clique
mkdir -p config/includes.chroot/etc/X11/xorg.conf.d
cat > config/includes.chroot/etc/X11/xorg.conf.d/40-pires-touchpad.conf <<'XCONF_EOF'
Section "InputClass"
    Identifier "Pires touchpad"
    MatchIsTouchpad "on"
    Driver "libinput"
    Option "Tapping" "on"
    Option "TappingDrag" "on"
    Option "NaturalScrolling" "false"
EndSection
XCONF_EOF

# ---------------------------------------------------------
# SCRIPTS QUE FAZEM O TRABALHO (a interface chama eles)
# ---------------------------------------------------------
cat > config/includes.chroot/usr/local/bin/pires-backup <<'BACKUP_EOF'
#!/bin/bash
# uso: pires-backup PARTICAO   (o disco de destino ja deve estar aberto em /mnt/destino)
SRC="$1"
fs=$(blkid -o value -s TYPE "$SRC")
case "$fs" in
  ntfs)           tool=partclone.ntfs ;;
  ext2|ext3|ext4) tool=partclone.extfs ;;
  vfat)           tool=partclone.vfat ;;
  exfat)          tool=partclone.exfat ;;
  btrfs)          tool=partclone.btrfs ;;
  xfs)            tool=partclone.xfs ;;
  *) echo "ERRO: tipo de partição não suportado: ${fs:-desconhecido}"; exit 2 ;;
esac
if ! mountpoint -q /mnt/destino; then
  echo "ERRO: o disco de destino não está aberto."
  exit 2
fi
out="/mnt/destino/$(basename "$SRC")-${fs}-$(date +%Y%m%d-%H%M).img.gz"
echo "Salvando $SRC em $(basename "$out")"
set -o pipefail
if "$tool" -c -s "$SRC" -o - | gzip -1 > "$out"; then
  sync
  echo "Backup salvo: $(basename "$out")"
  exit 0
else
  rm -f "$out"
  echo "ERRO ao salvar. Se for o Windows, desligue ele por completo (sem hibernar) e tente de novo."
  exit 1
fi
BACKUP_EOF

cat > config/includes.chroot/usr/local/bin/pires-restore <<'RESTORE_EOF'
#!/bin/bash
# uso: pires-restore ARQUIVO.img.gz PARTICAO_DESTINO
IMG="$1"
DST="$2"
name=$(basename "$IMG")
IFS=- read -r _ fs _ <<< "$name"
case "$fs" in
  ntfs)           tool=partclone.ntfs ;;
  ext2|ext3|ext4) tool=partclone.extfs ;;
  vfat)           tool=partclone.vfat ;;
  exfat)          tool=partclone.exfat ;;
  btrfs)          tool=partclone.btrfs ;;
  xfs)            tool=partclone.xfs ;;
  *) echo "ERRO: não entendi o tipo desse backup: $fs"; exit 2 ;;
esac
umount "$DST" 2>/dev/null
echo "Restaurando $name em $DST"
set -o pipefail
if gzip -dc "$IMG" | "$tool" -r -s - -o "$DST"; then
  sync
  echo "Backup restaurado em $DST"
  exit 0
else
  echo "ERRO na restauração."
  exit 1
fi
RESTORE_EOF

cat > config/includes.chroot/usr/local/bin/pires-fixboot <<'FIXBOOT_EOF'
#!/bin/bash
# uso: pires-fixboot PARTICAO_LINUX PARTICAO_EFI DISCO
# (use PARTICAO_EFI="" no modo BIOS, e DISCO="" no modo UEFI)
ROOT="$1"
EFI="$2"
DISK="$3"
umount -Rl /mnt/alvo 2>/dev/null
mkdir -p /mnt/alvo
if ! mount "$ROOT" /mnt/alvo; then
  echo "ERRO: não consegui abrir $ROOT"
  exit 1
fi
if [ ! -f /mnt/alvo/etc/default/grub ]; then
  echo "ERRO: não achei o GRUB nessa partição. Tem certeza que é a do Linux?"
  umount -Rl /mnt/alvo
  exit 1
fi
if [ -n "$EFI" ]; then
  mkdir -p /mnt/alvo/boot/efi
  if ! mount "$EFI" /mnt/alvo/boot/efi; then
    echo "ERRO: não consegui abrir a partição EFI $EFI"
    umount -Rl /mnt/alvo
    exit 1
  fi
fi
for d in dev proc sys run; do
  mount --rbind "/$d" "/mnt/alvo/$d"
done

cat > /mnt/alvo/tmp/pires-fix.sh <<'INNER_EOF'
#!/bin/bash
set -e
sed -i '/^#\?GRUB_DISABLE_OS_PROBER/d' /etc/default/grub
echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
if [ -n "$PIRES_EFI" ]; then
  ID=grub
  [ -d /boot/efi/EFI/ubuntu ] && ID=ubuntu
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="$ID" --recheck
else
  grub-install --recheck "$PIRES_DISK"
fi
update-grub
INNER_EOF
chmod +x /mnt/alvo/tmp/pires-fix.sh

echo "Reinstalando o GRUB..."
chroot /mnt/alvo env PIRES_EFI="$EFI" PIRES_DISK="$DISK" bash /tmp/pires-fix.sh
rc=$?
if [ -n "$EFI" ]; then
  echo
  efibootmgr -v 2>/dev/null | head -20
fi
rm -f /mnt/alvo/tmp/pires-fix.sh
umount -Rl /mnt/alvo 2>/dev/null
if [ $rc -eq 0 ]; then
  echo "GRUB reinstalado. O Windows deve aparecer na lista acima."
else
  echo "ERRO ao reinstalar o GRUB."
fi
exit $rc
FIXBOOT_EOF

chmod +x config/includes.chroot/usr/local/bin/pires-backup \
         config/includes.chroot/usr/local/bin/pires-restore \
         config/includes.chroot/usr/local/bin/pires-fixboot

echo ">> Construindo a ISO (demora uns 20 a 40 minutos)..."
lb build 2>&1 | tee build-log.txt

ISO=$(ls -1 *.iso | head -n 1)
if [ -z "$ISO" ]; then
  echo "!! Nenhuma ISO foi gerada."
  exit 1
fi
mv "$ISO" ../Pires-Recovery.iso
cd ..
ls -lh Pires-Recovery.iso
echo "Pronto: Pires-Recovery.iso"
