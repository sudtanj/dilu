IMAGE ?= dilu-runner:dev
TUN_DEVICE ?= /dev/net/tun
SHELL_FILES := bin/dilu-env bin/tail tests/run.sh tests/fake/bws tests/fake/curl tests/fake/dilu-env-cap .github/dockerhub-login.sh .github/check-main-run.sh \
	tests/fake/tailscale tests/fake/gh tests/check-tailscale.sh tests/check-tailscale-sum.sh \
	tests/check-size.sh tests/check-tun.sh tests/check-main-run.sh

.PHONY: lint image test check-size check-curl check-tls check-tailscale check-tailscale-sum check-tun-device

lint:
	shellcheck $(SHELL_FILES)

image:
	docker build -t $(IMAGE) .

# The fakes are mounted over the real binaries. tailscale is a symlink to tailscaled, so one fake serves both.
TEST_RUN = docker run --rm -v "$(CURDIR)/tests:/t:ro" -v "$(CURDIR)/tests/fake/bws:/usr/local/bin/bws:ro" \
	-v "$(CURDIR)/tests/fake/curl:/usr/local/libexec/dilu/curl:ro" \
	-v "$(CURDIR)/tests/fake/tailscale:/usr/local/libexec/dilu/tailscaled:ro" \
	-v "$(CURDIR)/.github/workflows:/.github/workflows:ro" \
	-v "$(CURDIR)/README.md:/README.md:ro" \
	-v "$(CURDIR)/docs/plans/tailscale/spec.md:/docs/plans/tailscale/spec.md:ro"

# Runs the suite inside the image, then the TUN tests as root and as the image's user.
test: check-tun-device
	$(TEST_RUN) $(if $(BODIES_DIR),-v "$(BODIES_DIR):/bodies") $(IMAGE) bash /t/run.sh
	@[ ! -e "$(TUN_DEVICE)" ] || { set -ex; \
		$(TEST_RUN) --user 0 --cap-add=NET_ADMIN --device=$(TUN_DEVICE) $(IMAGE) bash /t/run.sh tun; \
		$(TEST_RUN) --user 65532 --cap-add=NET_ADMIN --device=$(TUN_DEVICE) $(IMAGE) bash /t/run.sh tun-nocap; }

check-tun-device:
	@[ -e "$(TUN_DEVICE)" ] || if [ "$$CI" = true ]; then echo "TUN device $(TUN_DEVICE) is missing" >&2; exit 1; \
		else echo "skipping the TUN tests: no $(TUN_DEVICE)"; fi

# SIZE overrides the measured size, for tests/check-size.sh. .Size depends on the storage driver.
check-size:
	@size="$(SIZE)"; [ -n "$$size" ] || size=$$(docker image inspect --format '{{.Size}}' $(IMAGE)) || exit 1; \
	echo "image size: $$size bytes"; \
	echo "storage driver: $$(docker info --format '{{.Driver}}')"; \
	test "$$size" -le 100663296 || { echo "image exceeds 96 MiB budget" >&2; exit 1; }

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

# The real Tailscale binary: userspace mode as the image's user, then TUN mode as root.
check-tailscale:
	docker run --rm -v "$(CURDIR)/tests:/t:ro" $(IMAGE) bash /t/check-tailscale.sh
	docker run --rm -v "$(CURDIR)/tests:/t:ro" --user 0 --cap-add=NET_ADMIN --device=$(TUN_DEVICE) \
		$(IMAGE) bash /t/check-tailscale.sh tun

check-tailscale-sum:
	tests/check-tailscale-sum.sh
