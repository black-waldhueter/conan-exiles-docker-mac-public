# =============================================================================
# Conan Exiles Dedicated Server — native Linux server (Enhanced, UE5)
# Apple Silicon via linux/amd64 (Rosetta-Emulation von Docker Desktop)

# Author:  Waldhüter (github.com/black-waldhueter)
# Project: conan-exiles-docker-mac-public
# License: see LICENSE
# =============================================================================
# Proven facts (research): Conan Exiles Enhanced
# (as of May 5, 2026) ships a NATIVE x86_64 Linux server (App 443030,
# Linux depot 443032). No Wine, no xvfb, no Windows depot needed —
# unlike the Enshrouded branch-B stack (whose chain is still used here:
# DepotDownloader update-on-start, loud errors, runtime log).
#
# Exiled Lands + Isle of Siptah are REGIONS of ONE world in Enhanced — both
# load in one standard save, map travel via an in-game NPC. No separate
# Siptah server needed; Siptah-only is officially ruled out.

FROM --platform=linux/amd64 debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
    ca-certificates curl unzip bash procps file jq python3 \
    libicu72 libssl3 libcurl4 libnss3 zlib1g \
 && rm -rf /var/lib/apt/lists/*

# .NET 8 runtime (DepotDownloader linux-x64) — proven chain from the Enshrouded stack
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh \
 && chmod +x /tmp/dotnet-install.sh \
 && /tmp/dotnet-install.sh --channel 8.0 --runtime dotnet --install-dir /usr/share/dotnet \
 && ln -sf /usr/share/dotnet/dotnet /usr/bin/dotnet \
 && rm -f /tmp/dotnet-install.sh

# DepotDownloader (linux/amd64 — runs under the amd64 emulation)
ARG DEPOT_DOWNLOADER_VERSION=3.4.0
RUN curl -fsSL "https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${DEPOT_DOWNLOADER_VERSION}/DepotDownloader-linux-x64.zip" -o /tmp/dd.zip \
 && mkdir -p /depotdownloader \
 && unzip /tmp/dd.zip -d /depotdownloader \
 && chmod +x /depotdownloader/DepotDownloader \
 && rm -f /tmp/dd.zip

RUN groupadd -g 1000 steam && useradd -u 1000 -g 1000 -m -s /bin/bash steam \
 && mkdir -p /home/steam/server /mnt/conan/server \
 && chown -R steam:steam /home/steam /mnt/conan

COPY --chown=steam:steam scripts/start.sh /opt/bin/start.sh
COPY --chown=steam:steam templates/ /opt/game/templates/
COPY branding /branding

RUN chmod +x /opt/bin/start.sh

USER steam
WORKDIR /home/steam/server

EXPOSE 7777/udp 7778/udp 27016/udp 27015/udp 25575/tcp

# HEALTHCHECK: the server process must be visible (start incl. depot download
# ~4.3 GB + -validate hashing takes time under emulation — hence a 12m start period)
HEALTHCHECK --start-period=12m --interval=60s --timeout=10s \
    CMD pgrep -f "ConanSandboxServer" >/dev/null || exit 1

ENTRYPOINT ["/opt/bin/start.sh"]
