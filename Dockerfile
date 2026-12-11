# syntax=docker/dockerfile:1

# Shared self-contained runtime patch. Identical stages reuse the runner's Docker cache.
FROM docker.io/library/golang:1.27.5-trixie@sha256:0927a69e8e51ee2a7c8a9eebd81faf0dc9b363f3192a7e84f8c9b41635565f3c AS doxa-php-go
FROM docker.io/dunglas/frankenphp:1.14.1-builder-php8.4.28-bookworm@sha256:5ac491449bbbce72a5c41b718593135262cae81e9c6468a1f7a421860a54da92 AS doxa-php-build
ENV GOMAXPROCS=2 GOFLAGS=-p=2 GOMEMLIMIT=3GiB GOTOOLCHAIN=local
RUN rm -rf /usr/local/go
COPY --from=doxa-php-go /usr/local/go /usr/local/go
WORKDIR /go/src/app
RUN --mount=type=cache,target=/root/.cache/go-build,sharing=locked --mount=type=cache,target=/go/pkg/mod,sharing=locked go get golang.org/x/net@v0.64.0 && go mod tidy \
 && cd caddy && go get golang.org/x/net@v0.64.0 && go mod tidy
WORKDIR /go/src/app/caddy/frankenphp
# Keep CGo compiler artifacts inside this PHP-specific layer; PHP headers differ by variant.
RUN GOBIN=/out ../../go.sh install -ldflags "-w -s -X 'github.com/caddyserver/caddy/v2.CustomVersion=FrankenPHP v1.14.1 PHP ${PHP_VERSION} Caddy' -X 'github.com/caddyserver/caddy/v2.CustomBinaryName=frankenphp' -X 'github.com/caddyserver/caddy/v2/modules/caddyhttp.ServerHeader=FrankenPHP Caddy'" \
 && /out/frankenphp version \
 && go version -m /out/frankenphp | grep -F 'golang.org/x/net' | grep -F 'v0.64.0'

FROM docker.io/library/composer:2.8 AS vendor
WORKDIR /app
COPY composer.json composer.lock ./
RUN composer install --no-dev --no-scripts --no-autoloader --prefer-dist --no-interaction --no-progress --ignore-platform-reqs
COPY . .
RUN composer dump-autoload --no-dev --classmap-authoritative --no-interaction

FROM docker.io/library/node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS assets
WORKDIR /app
COPY package.json package-lock.json .gitignore vite.config.js ./
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY resources ./resources
RUN npm run build

FROM docker.io/dunglas/frankenphp:1.14.1-php8.4.28-bookworm@sha256:c5f78847952eddfc79cb9bad26068f0a8c10fa2064e87e3fd301c07689b8c22e
# Patched Go runtime; retain the upstream file capability until the app removes it for its port.
COPY --from=doxa-php-build /out/frankenphp /usr/local/bin/frankenphp
RUN setcap cap_net_bind_service=+ep /usr/local/bin/frankenphp
# Extensions are compiled first; then pending Debian security updates are applied and the compiler
# toolchain and kernel headers (linux-libc-dev) are purged, so no build-only packages ship.
RUN echo 'Security package refresh 2026-12-11' \
 && install-php-extensions bcmath intl opcache pcntl pdo_pgsql \
    && apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get purge -y --auto-remove $PHPIZE_DEPS linux-libc-dev libc6-dev \
    && rm -rf /var/lib/apt/lists/* \
    && php -m | grep -qi pdo_pgsql \
    && cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini" \
    && setcap -r /usr/local/bin/frankenphp \
    && chown -R www-data:www-data /config /data
WORKDIR /app
COPY --chown=www-data:www-data . .
COPY --chown=www-data:www-data --from=vendor /app/vendor ./vendor
COPY --chown=www-data:www-data --from=assets /app/public/build ./public/build
# The migration init container runs with a read-only root filesystem, so the package manifest must already exist.
RUN php artisan package:discover --ansi && chown -R www-data:www-data bootstrap/cache
USER www-data
EXPOSE 8000
ENTRYPOINT ["docker/entrypoint.sh"]
CMD ["php", "artisan", "octane:frankenphp", "--host=0.0.0.0", "--port=8000", "--workers=2", "--max-requests=500"]
