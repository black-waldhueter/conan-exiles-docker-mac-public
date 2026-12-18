# =============================================================================
# Conan Exiles Dedicated Server — nativer Linux-Server (Enhanced, UE5)
# Apple Silicon via linux/amd64 (Rosetta-Emulation von Docker Desktop)
# =============================================================================
# Beweislage (Recherche 14.11. + Quälgeist-Review): Conan Exiles Enhanced
# (seit 5. Mai 2026) liefert einen NATIVEN x86_64-Linux-Server (App 443030,
# Linux-Depot 443032). Kein Wine, kein xvfb, kein Windows-Depot nötig —
# anders als beim Enshrouded-Zweig-B-Stack (dessen Kette hier trotzdem
# genutzt wird: DepotDownloader-Update-on-Start, laute Fehler, Runtime-Log).
#
# Exiled Lands + Isle of Siptah sind in Enhanced REGIONS einer Welt — beide
# laden im Standard-Save, Map-Travel via Ingame-NPC. Kein separater
# Siptah-Server nötig; Siptah-only-Gegenteil ist offiziell ausgeschlossen.

FROM --platform=linux/amd64 debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
    ca-certificates curl unzip bash procps file jq python3 \
    libicu72 libssl3 libcurl4 libnss3 zlib1g \
 && rm -rf /var/lib/apt/lists/*

# .NET 8 Runtime (DepotDownloader linux-x64) — bewährte Kette aus Enshrouded-Stack
RUN curl -sL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh \
 && chmod +x /tmp/dotnet-install.sh \
 && /tmp/dotnet-install.sh --channel 8.0 --runtime dotnet --install-dir /usr/share/dotnet \
 && ln -sf /usr/share/dotnet/dotnet /usr/bin/dotnet \
 && rm -f /tmp/dotnet-install.sh

# DepotDownloader (linux/amd64 — läuft unter der amd64-Emulation, beweislich 13.10/15.10)
ARG DEPOT_DOWNLOADER_VERSION=3.4.0
RUN curl -sL "https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${DEPOT_DOWNLOADER_VERSION}/DepotDownloader-linux-x64.zip" -o /tmp/dd.zip \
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

EXPOSE 7777/udp 7778/udp 27015/udp 25575/tcp

# HEALTHCHECK: Serverprozess muss sichtbar sein (Start inkl. Depot-Download
# ~4,3 GB + -validate-Hashing dauert unter Emulation — daher 12m Start-Periode)
HEALTHCHECK --start-period=12m --interval=60s --timeout=10s \
    CMD pgrep -f "ConanSandboxServer" >/dev/null || exit 1

ENTRYPOINT ["/opt/bin/start.sh"]
