# syntax=docker/dockerfile:1
# check=skip=SecretsUsedInArgOrEnv
ARG PHP_VERSION=8.5
# The official image sets ENV PHP_VERSION to the full release (8.3.38), which shadows an ARG of the same name.
ARG PHP_MINOR_VERSION=${PHP_VERSION}

FROM php:${PHP_VERSION}-fpm AS base
ARG PHP_MINOR_VERSION
ARG PHP_EXTENSIONS="amqp apcu bcmath calendar exif ffi ftp gd gettext gmp http igbinary imagick intl mysqli pcntl pdo_mysql pdo_pgsql pgsql raphf redis shmop soap sockets sysvmsg sysvsem sysvshm xsl yaml zip"

RUN <<EOF
    set -e
    apt-get update
    apt-get -y install --no-install-suggests --no-install-recommends \
        libfcgi-bin \
        ca-certificates \
        curl \
        locales \
        cron \
        ghostscript \
        imagemagick \
        nano \
        openssl \
        supervisor \
        tar \
        unzip \
        webp \
        zip
    rm -rf /etc/cron.*/*
EOF

COPY --from=mlocati/php-extension-installer /usr/bin/install-php-extensions /usr/local/bin/

RUN <<EOF
    set -e
    # opcache is compiled in since 8.5
    install-php-extensions ${PHP_EXTENSIONS} $(dpkg --compare-versions "${PHP_MINOR_VERSION}" lt "8.5" && echo opcache)
    apt-get -y autoremove
    find /var/log -type f -name "*.log" -delete
    rm -rf /var/lib/apt/lists/* /var/cache/ldconfig/aux-cache
EOF

COPY --from=ghcr.io/tideways/cli:latest /usr/bin/tideways /usr/bin/tideways
COPY --from=ghcr.io/tideways/php:latest /tideways/ /tideways/
RUN docker-php-ext-enable --ini-name tideways.ini "$(php /tideways/get-ext-path.php)"

# The official image ships no php.ini
RUN cp "${PHP_INI_DIR}/php.ini-production" "${PHP_INI_DIR}/php.ini"

ENV DEBIAN_FRONTEND=noninteractive \
    TZ="Europe/Berlin" \
    LANG="C.UTF-8" \
    TERM=xterm-256color

ENV PHP_VERSION=${PHP_MINOR_VERSION} \
    PHP_DISPLAY_ERRORS=1 \
    PHP_DISPLAY_STARTUP_ERRORS=1 \
    PHP_MEMORY_LIMIT=128m \
    PHP_MAX_EXECUTION_TIME=30 \
    PHP_MAX_INPUT_VARS=1500 \
    PHP_ASSERT=-1 \
    PHP_POST_MAX_SIZE=100M \
    PHP_UPLOAD_MAX_FILESIZE=100M \
    PHP_MAX_FILE_UPLOADS=30 \
    PHP_OPCACHE_ENABLE_FILE_OVERRIDE=0 \
    PHP_OPCACHE_INTERNED_STRINGS_BUFFER=8 \
    PHP_OPCACHE_MEMORY_CONSUMPTION=128 \
    PHP_OPCACHE_MAX_ACCELERATED_FILES=10000 \
    PHP_OPCACHE_PRELOAD_USER=www-data \
    PHP_OPCACHE_ENABLE_CLI=0 \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=1 \
    PHP_OPCACHE_FILE_CACHE="/tmp/opcache" \
    PHP_OPCACHE_FILE_CACHE_ONLY=0 \
    PHP_OPCACHE_REVALIDATE_FREQ=2 \
    PHP_REALPATH_CACHE_TTL=120 \
    PHP_REALPATH_CACHE_SIZE=4M \
    PHP_XDEBUG_HOST=host.docker.internal \
    PHP_XDEBUG_MODE=off \
    PHP_XDEBUG_PATH_MAPPING=0 \
    PHP_SESSION_COOKIE_LIFETIME=0 \
    PHP_SESSION_HANDLER=files \
    PHP_SESSION_SAVE_PATH="" \
    PHP_SESSION_GC_MAXLIFETIME=1440 \
    PHP_FPM_PM_MAX_CHILDREN=10 \
    PHP_FPM_PM_START_SERVERS=3 \
    PHP_FPM_PM_MIN_SPARE_SERVERS=2 \
    PHP_FPM_PM_MAX_SPARE_SERVERS=4 \
    PHP_FPM_PM_MAX_REQUESTS=1000 \
    TIDEWAYS_APIKEY="" \
    TIDEWAYS_AUTO_START=1 \
    TIDEWAYS_DAEMON="tcp://tideways-daemon:9135" \
    TIDEWAYS_SAMPLERATE=25

# Install locales
RUN <<EOF
    set -e
    for locale in de_DE en_GB en_US es_ES fr_FR nl_NL pt_PT it_IT; do
        echo "${locale}.UTF-8 UTF-8" >> /etc/locale.gen
    done
    locale-gen
EOF

# Install dev certificates
COPY certs/* /usr/share/ca-certificates/netlogix/
RUN echo "netlogix/docker-dev-ca.crt" >> /etc/ca-certificates.conf && update-ca-certificates

RUN mkdir -p "/run/php/" \
    && chown -R www-data:www-data /run/php/ \
    && chmod 755 /run/php/ \
    && mkdir -p ${PHP_OPCACHE_FILE_CACHE} \
    && chown -R www-data:www-data ${PHP_OPCACHE_FILE_CACHE} \
    && touch /var/log/xdebug.log \
    && chown www-data:www-data /var/log/xdebug.log

RUN touch /var/run/supervisord.pid \
    && chown www-data:www-data /var/run/supervisord.pid

# Config files, zz-docker.conf would override our pool settings
COPY config/conf.d /usr/local/etc/php/conf.d/
RUN rm /usr/local/etc/php-fpm.d/zz-docker.conf
COPY config/fpm/pool.d /usr/local/etc/php-fpm.d/
COPY config/fpm-${PHP_VERSION}/pool.d /usr/local/etc/php-fpm.d/

# Paths of the Ubuntu based images, so projects can keep their COPY targets and scripts
RUN <<EOF
    set -e
    mkdir -p /etc/php/${PHP_VERSION}/cli /etc/php/${PHP_VERSION}/fpm
    ln -s /usr/local/etc/php/conf.d /etc/php/${PHP_VERSION}/cli/conf.d
    ln -s /usr/local/etc/php/conf.d /etc/php/${PHP_VERSION}/fpm/conf.d
    ln -s /usr/local/etc/php-fpm.d /etc/php/${PHP_VERSION}/fpm/pool.d
    ln -s /usr/local/sbin/php-fpm /usr/sbin/php-fpm
    ln -s /usr/local/sbin/php-fpm /usr/sbin/php-fpm${PHP_VERSION}
    # cron runs jobs with a minimal PATH that excludes /usr/local/bin
    ln -s /usr/local/bin/php /usr/bin/php
EOF

# Config files
COPY config/bash /root/
COPY config/bash/.bashrc /etc/bash.bashrc

# Test php-fpm config, php info and that no extension of the Ubuntu based images got lost
RUN php-fpm -tt
RUN php -i
RUN EXT="${PHP_EXTENSIONS} tideways" php -r 'foreach (explode(" ", getenv("EXT")) as $e) { extension_loaded($e) || exit("missing extension: $e\n"); } extension_loaded("Zend OPcache") || exit("missing extension: opcache\n");'
# Fail the build if the GHSA-8mjj-2r7p-4hg2 mitigation gets lost.
RUN php -r 'exit(ini_get("zend.exception_ignore_args") === "1" ? 0 : 1);'

WORKDIR /var/www

FROM base AS php-fpm

COPY fpm /usr/local/bin/

STOPSIGNAL SIGTERM
EXPOSE 9000

HEALTHCHECK --interval=10s --timeout=3s --start-period=60s --start-interval=2s --retries=3 CMD php-fpm-healthcheck || exit 1
ENTRYPOINT ["docker-php-entrypoint"]
CMD ["php-fpm"]

FROM base AS php-cli

STOPSIGNAL SIGTERM

ENV PHP_MEMORY_LIMIT=-1 \
    PHP_MAX_EXECUTION_TIME=-1

COPY cli/docker-php-entrypoint /usr/local/bin/

ENTRYPOINT ["docker-php-entrypoint"]
CMD ["php", "-a"]

FROM php-cli AS php-cron

WORKDIR /var/www

COPY --chmod=0755 cron/docker-cron-entrypoint /usr/local/bin/

ENTRYPOINT ["docker-cron-entrypoint"]
CMD ["cron", "-f", "-l", "2"]

FROM php-cli AS php-supervisor

COPY supervisor/docker-supervisor-entrypoint /usr/local/bin/
COPY supervisor/supervisord.conf /etc/supervisor/supervisord.conf

USER www-data

ENTRYPOINT ["docker-supervisor-entrypoint"]
CMD ["supervisord", "-n", "-c", "/etc/supervisor/supervisord.conf"]

# Dev PHP fpm
FROM php-fpm AS php-fpm-dev

ENV PHP_ASSERT=1 \
    COMPOSER_CACHE_DIR=/.cache/composer/ \
    YARN_CACHE_FOLDER=/.cache/yarn/ \
    npm_config_cache=/.cache/npm/ \
    TIDEWAYS_DAEMON=""

# enable debugging with PhpStorm
ENV PHP_IDE_CONFIG="serverName=localhost"

RUN <<EOF
    set -e
    apt-get update
    apt-get -y install --no-install-suggests --no-install-recommends openssh-client git patch
    install-php-extensions xdebug
    apt-get -y autoremove
    find /var/log -type f -name "*.log" -delete
    rm -rf /var/lib/apt/lists/* /var/cache/ldconfig/aux-cache
EOF

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer
COPY dev/scripts /usr/local/bin/

# Dev PHP cli
FROM php-fpm-dev AS php-cli-dev

STOPSIGNAL SIGTERM

ENV PHP_MEMORY_LIMIT=-1
ENV PHP_MAX_EXECUTION_TIME=-1

COPY cli/docker-php-entrypoint /usr/local/bin/

# Disabling the health check of the descendant php-fpm-dev image, since the production php-cron image does neither have a healthcheck.
HEALTHCHECK NONE
ENTRYPOINT ["docker-php-entrypoint"]
CMD ["php", "-a"]

# Dev PHP cron
FROM php-cli-dev AS php-cron-dev

WORKDIR /var/www

COPY --chmod=0755 cron/docker-cron-entrypoint /usr/local/bin/

# Disabling the health check of the descendant php-fpm-dev image, since the production php-cron image does neither have a healthcheck.
HEALTHCHECK NONE
ENTRYPOINT ["docker-cron-entrypoint"]
CMD ["cron", "-f", "-l", "2"]
