FROM postgres:18.4-bookworm

# The official PostgreSQL image already contains the PostgreSQL 18 client.
# PostGIS' "postgis" Debian package supplies shp2pgsql/pgsql2shp.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        aria2 \
        ca-certificates \
        postgis \
        unzip \
        wget \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/tiger-loader

COPY setup.sh /opt/tiger-loader/setup.sh
COPY sql /opt/tiger-loader/sql

RUN chmod 0755 /opt/tiger-loader/setup.sh \
    && mkdir -p /data/tiger/temp /data/tiger/generated /data/tiger/logs

VOLUME ["/data/tiger"]

ENTRYPOINT ["/opt/tiger-loader/setup.sh"]
