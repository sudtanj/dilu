IMAGE ?= dilu-runner:dev
SHELL_FILES := bin/dilu-env bin/tail tests/run.sh tests/fake/bws tests/fake/curl tests/fake/dilu-env-cap .github/dockerhub-login.sh

.PHONY: lint image test check-size check-curl check-tls

lint:
	shellcheck $(SHELL_FILES)

image:
	docker build -t $(IMAGE) .

# Runs the suite inside the image, with the fake bws mounted over the real one.
test:
	docker run --rm -v "$(CURDIR)/tests:/t:ro" -v "$(CURDIR)/tests/fake/bws:/usr/local/bin/bws:ro" \
		-v "$(CURDIR)/tests/fake/curl:/usr/local/libexec/dilu/curl:ro" \
		$(if $(BODIES_DIR),-v "$(BODIES_DIR):/bodies") $(IMAGE) bash /t/run.sh

check-size:
	@size=$$(docker image inspect --format '{{.Size}}' $(IMAGE)); \
	echo "image size: $$size bytes"; \
	test "$$size" -le 67108864 || { echo "image exceeds 64 MiB budget" >&2; exit 1; }

check-curl:
	@out=$$(docker run --rm --entrypoint /usr/local/libexec/dilu/curl $(IMAGE) -V) || exit 1; \
	echo "$$out"; \
	test "$$(printf '%s\n' "$$out" | sed -n 's/^Protocols: //p')" = "http https" || { echo "curl lists protocols besides http and https" >&2; exit 1; }; \
	printf '%s\n' "$$out" | grep -Eq '^curl .*OpenSSL/' || { echo "curl has no OpenSSL backend" >&2; exit 1; }

check-tls:
	@code=$$(docker run --rm --entrypoint /usr/local/libexec/dilu/curl $(IMAGE) -q --noproxy '*' --tlsv1.2 \
		--proto =https --cacert /etc/ssl/certs/ca-certificates.crt --silent --max-time 30 \
		--output /dev/null --write-out '%{http_code}' https://github.com); \
	echo "https://github.com: HTTP $$code"; \
	test "$$code" = 200 || { echo "TLS or CA bundle check failed" >&2; exit 1; }
