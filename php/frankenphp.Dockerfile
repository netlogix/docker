# syntax=docker/dockerfile:1
# FrankenPHP is pinned: the moving php<version> tag served v1.13.0, where `frankenphp php-cli script`
# shifts $argv (script in argv[1]) and breaks Symfony's bin/console (php/frankenphp#2690, fixed in 1.13.1).
# renovate: datasource=docker depName=dunglas/frankenphp packageName=dunglas/frankenphp versioning=semver
ARG FRANKENPHP_VERSION=1.14.2
ARG PHP_VERSION=8.4

# own stage on the bare base image: builds in parallel to frankenphp-base and stays cached when that changes
FROM dunglas/frankenphp:${FRANKENPHP_VERSION}-php${PHP_VERSION} AS xdebug
RUN install-php-extensions xdebug && cp "$(php -r 'echo ini_get("extension_dir");')/xdebug.so" /xdebug.so

FROM dunglas/frankenphp:${FRANKENPHP_VERSION}-php${PHP_VERSION} AS frankenphp-base
RUN <<EOF
    set -e
    apt-get update -y
    apt-get upgrade -y
    apt-get -y install --no-install-suggests --no-install-recommends \
        ca-certificates \
        cron \
        ghostscript \
        imagemagick \
        libxslt1-dev \
        nano \
        openssl \
        supervisor \
        tar \
        unzip \
        vim \
        webp \
        zip
    rm -rf /var/cache/apt/archives /var/lib/apt/lists/*
EOF

RUN <<EOF
    set -e
    install-php-extensions \
        amqp \
        apcu \
        bcmath \
        bz2 \
        curl \
        ffi \
        gd \
        gmp \
        igbinary \
        imagick \
        intl \
        mbstring \
        mysqli \
        opcache \
        pcntl \
        pdo_mysql \
        pdo_pgsql \
        pgsql \
        raphf \
        readline \
        redis \
        soap \
        sockets \
        sqlite3 \
        xml \
        xsl \
        yaml \
        zip \
        zstd
    rm -rf /var/cache/apt/archives /var/lib/apt/lists/*
EOF

# Install dev certificates
COPY certs/* /usr/share/ca-certificates/netlogix/
RUN echo "netlogix/docker-dev-ca.crt" >> /etc/ca-certificates.conf && update-ca-certificates

COPY --from=ghcr.io/tideways/cli:latest /usr/bin/tideways /usr/bin/tideways
COPY --from=ghcr.io/tideways/php:latest /tideways/ /tideways/
RUN set -ex; \
    docker-php-ext-enable --ini-name tideways.ini "$(php /tideways/get-ext-path.php)";

RUN <<EOF
  mkdir -p /var/www
  mkdir -p /var/www/var/chromium
  setcap CAP_NET_BIND_SERVICE=+eip /usr/local/bin/frankenphp;
  chown -R www-data:www-data /data/caddy
  chown -R www-data:www-data /config/caddy
  chown -R www-data:www-data /etc/frankenphp
  chown -R www-data:www-data /var/www
EOF

ENV PHP_VERSION=${PHP_VERSION} \
    PHP_DISPLAY_ERRORS=0 \
    PHP_DISPLAY_STARTUP_ERRORS=0 \
    PHP_MEMORY_LIMIT=512m \
    PHP_MAX_EXECUTION_TIME=300 \
    PHP_MAX_INPUT_VARS=1500 \
    PHP_ASSERT=-1 \
    PHP_POST_MAX_SIZE=128m \
    PHP_UPLOAD_MAX_FILESIZE=128m \
    PHP_MAX_FILE_UPLOADS=30 \
    PHP_OPCACHE_ENABLE_FILE_OVERRIDE=1 \
    PHP_OPCACHE_INTERNED_STRINGS_BUFFER=20 \
    PHP_OPCACHE_MEMORY_CONSUMPTION=128 \
    PHP_OPCACHE_MAX_ACCELERATED_FILES=10000 \
    PHP_OPCACHE_PRELOAD_USER=www-data \
    PHP_OPCACHE_ENABLE_CLI=0 \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=1 \
    PHP_OPCACHE_FILE_CACHE="" \
    PHP_OPCACHE_FILE_CACHE_ONLY=0 \
    PHP_OPCACHE_REVALIDATE_FREQ=2 \
    PHP_REALPATH_CACHE_TTL=3600 \
    PHP_REALPATH_CACHE_SIZE=4M \
    PHP_XDEBUG_HOST=host.docker.internal \
    PHP_XDEBUG_MODE=off \
    PHP_SESSION_COOKIE_LIFETIME=0 \
    PHP_SESSION_HANDLER=files \
    PHP_SESSION_SAVE_PATH="" \
    PHP_SESSION_GC_MAXLIFETIME=1440 \
    COMPOSER_CACHE_DIR=/.cache/composer/ \
    TIDEWAYS_APIKEY="" \
    TIDEWAYS_AUTO_START=1 \
    TIDEWAYS_DAEMON="tcp://tideways-daemon:9135" \
    TIDEWAYS_SAMPLERATE=25

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

COPY ./config/conf.d/ /usr/local/etc/php/conf.d/
# Fail the build if the GHSA-8mjj-2r7p-4hg2 mitigation gets lost.
RUN php -r 'exit(ini_get("zend.exception_ignore_args") === "1" ? 0 : 1);'

WORKDIR /var/www

COPY --chown=www-data:www-data ./config/caddy/*.caddyfile /etc/frankenphp/Caddyfile.d/
USER www-data

RUN frankenphp adapt --config /etc/frankenphp/Caddyfile --pretty --validate

HEALTHCHECK NONE

FROM frankenphp-base AS frankenphp

# collect frankenphp_* and caddy_http_* metrics on :2020 (scraped by telegraf); projects overriding CADDY_GLOBAL_OPTIONS must keep "metrics"
ENV CADDY_GLOBAL_OPTIONS=metrics

HEALTHCHECK --interval=10s --timeout=2s --start-period=60s --start-interval=2s --retries=3 \
  CMD curl --fail --silent http://localhost:8080/health-check || exit 1

EXPOSE 2020

FROM frankenphp-base AS frankenphp-cli
ENTRYPOINT [ "frankenphp", "php-cli" ]
CMD []

FROM frankenphp-base AS frankenphp-cron

USER root

ENV CRONTAB_PATH=/var/www/config/crontab
# cron runs jobs with a minimal PATH (/usr/bin:/bin) that excludes /usr/local/bin, so
# crontab entries calling plain `php` would fail without this symlink
RUN ln -s /usr/local/bin/php /usr/bin/php

ENTRYPOINT ["/bin/sh", "-c", "env > /etc/environment && crontab -u www-data - < \"$CRONTAB_PATH\" && exec cron -f"]
CMD []

FROM frankenphp-base AS frankenphp-base-dev

USER root

ENV PHP_XDEBUG_HOST=host.docker.internal \
    PHP_XDEBUG_MODE=off \
    PHP_ASSERT=1 \
    COMPOSER_CACHE_DIR=/.cache/composer/ \
    YARN_CACHE_FOLDER=/.cache/yarn/ \
    npm_config_cache=/.cache/npm/ \
    TIDEWAYS_DAEMON=""

# enable debugging with PhpStorm
ENV PHP_IDE_CONFIG="serverName=localhost"

RUN --mount=type=bind,from=xdebug,source=/xdebug.so,target=/tmp/xdebug.so <<EOF
    set -e
    apt-get update
    apt-get install -y git
    cp /tmp/xdebug.so "$(php -r 'echo ini_get("extension_dir");')/"
    rm -rf /var/cache/apt/archives /var/lib/apt/lists/*
EOF

RUN <<EOF
cat > /usr/local/etc/php/conf.d/docker-php-ext-xdebug.ini << 'EOL'
[xdebug]
zend_extension=xdebug.so
xdebug.client_host=${PHP_XDEBUG_HOST}
xdebug.client_port=9003
xdebug.mode=${PHP_XDEBUG_MODE}
xdebug.start_with_request=yes
xdebug.idekey=PHPSTORM
xdebug.log_level=1
xdebug.log=/var/log/xdebug.log
xdebug.max_nesting_level=1000
EOL
EOF

COPY dev/scripts /usr/local/bin/

USER www-data

FROM frankenphp-base-dev AS frankenphp-dev

# collect frankenphp_* and caddy_http_* metrics on :2020 (scraped by telegraf); projects overriding CADDY_GLOBAL_OPTIONS must keep "metrics"
ENV CADDY_GLOBAL_OPTIONS=metrics

HEALTHCHECK --interval=10s --timeout=2s --start-period=60s --start-interval=2s --retries=3 \
  CMD curl --fail --silent http://localhost:8080/health-check || exit 1

EXPOSE 2020

FROM frankenphp-base-dev AS frankenphp-cli-dev
ENTRYPOINT [ "frankenphp", "php-cli" ]
CMD []

FROM frankenphp-base-dev AS frankenphp-cron-dev

USER root

ENV CRONTAB_PATH=/var/www/config/crontab
# cron runs jobs with a minimal PATH (/usr/bin:/bin) that excludes /usr/local/bin, so
# crontab entries calling plain `php` would fail without this symlink
RUN ln -s /usr/local/bin/php /usr/bin/php

ENTRYPOINT ["/bin/sh", "-c", "env > /etc/environment && crontab -u www-data - < \"$CRONTAB_PATH\" && exec cron -f"]
CMD []
