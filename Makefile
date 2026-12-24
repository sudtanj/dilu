IMAGE ?= dilu-runner:dev
SHELL_FILES := bin/dilu-env bin/tail tests/run.sh tests/fake/bws .github/dockerhub-login.sh

.PHONY: lint image test check-size

lint:
	shellcheck $(SHELL_FILES)

image:
	docker build -t $(IMAGE) .

# Runs the suite inside the image, with the fake bws mounted over the real one.
test:
	docker run --rm -v "$(CURDIR)/tests:/t:ro" -v "$(CURDIR)/tests/fake/bws:/usr/local/bin/bws:ro" $(IMAGE) bash /t/run.sh

check-size:
	@size=$$(docker image inspect --format '{{.Size}}' $(IMAGE)); \
	echo "image size: $$size bytes"; \
	test "$$size" -le 67108864 || { echo "image exceeds 64 MiB budget" >&2; exit 1; }
