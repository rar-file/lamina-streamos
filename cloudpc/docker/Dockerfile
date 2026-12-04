# A Lamina cloud PC as a container: Linux Mint 22.3 with Cinnamon on a virtual 1920x1200 screen,
# Sunshine (NVENC on the server's GPU, which the container gets as device files + the host's own
# driver libraries, mounted read-only by lamina-cloudpc-docker), PulseAudio, and Lamina Host
# (lamina-hostlink) on Lamina Link. No published ports: it is reachable over Lamina Link only.
FROM linuxmintd/mint22.3-amd64

ENV DEBIAN_FRONTEND=noninteractive LANG=en_GB.UTF-8
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      cinnamon cinnamon-session cinnamon-settings-daemon cinnamon-screensaver cinnamon-control-center \
      nemo gnome-terminal xed mint-themes mint-y-icons mint-x-icons adwaita-icon-theme \
      fonts-dejavu-core fonts-ubuntu fonts-noto-color-emoji \
      xvfb x11-xserver-utils xauth dbus-x11 dbus-user-session at-spi2-core \
      pulseaudio pulseaudio-utils libgl1-mesa-dri mesa-utils \
      python3 python3-evdev python3-xlib ca-certificates curl locales tzdata sudo firefox \
 && sed -i 's/^# *en_GB.UTF-8/en_GB.UTF-8/' /etc/locale.gen && locale-gen \
 && rm -rf /var/lib/apt/lists/*

# Sunshine 2026.914 (LizardByte's Ubuntu 24.04 build; Mint 22 is Ubuntu 24.04 underneath)
COPY sunshine.deb /tmp/sunshine.deb
RUN apt-get update && apt-get install -y --no-install-recommends /tmp/sunshine.deb \
 && rm -rf /var/lib/apt/lists/* /tmp/sunshine.deb

# the screen: Xorg with the dummy driver (real 60 Hz modes; with Xvfb's rate-less modes Cinnamon's
# compositor kept one core busy at idle); Mint's own artwork (wallpaper, themes, defaults)
COPY xorg-dummy.conf /etc/X11/lamina-dummy.conf
RUN apt-get update && apt-get install -y --no-install-recommends \
      xserver-xorg-core xserver-xorg-video-dummy mint-artwork mint-cursor-themes mpv \
 && rm -rf /var/lib/apt/lists/*

# the desktop user "mint", uid 1000 (the base image's own uid-1000 user is renamed)
RUN u=$(getent passwd 1000 | cut -d: -f1); \
    if [ -n "$u" ] && [ "$u" != mint ]; then g=$(id -gn "$u"); usermod -l mint -d /home/mint -m "$u"; groupmod -n mint "$g"; fi; \
    id mint >/dev/null 2>&1 || useradd -m -u 1000 -s /bin/bash mint; \
    usermod -aG sudo -s /bin/bash mint
COPY lamina-hostlink /usr/local/bin/lamina-hostlink
COPY entry.sh session.sh lock.sh input_bridge.py watchdog.py stats_receiver.py res.sh apps.py robot_motion.sh /opt/lamina/
RUN chmod 0755 /usr/local/bin/lamina-hostlink /opt/lamina/*.sh /opt/lamina/*.py

ENTRYPOINT ["/opt/lamina/entry.sh"]
