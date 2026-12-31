.DEFAULT_GOAL := help

TEST_IMAGE := wdttest:latest

help: ## Show available targets
	@grep -hE '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-30s\033[0m %s\n", $$1, $$2}'

test: ## Run the CLI regression suite
	bash tests/regression.sh

image: ## Build the Docker test image
	docker build --tag '$(TEST_IMAGE)' .

shell: image ## Open a shell in the Docker test container
	docker run --rm -it '$(TEST_IMAGE)'

clean-image: ## Remove the Docker test image
	@image_id=$$(docker image ls --quiet --filter 'reference=$(TEST_IMAGE)') || exit 1; \
	if [ -n "$$image_id" ]; then \
		docker image rm --force '$(TEST_IMAGE)'; \
	fi

.PHONY: help test image shell clean-image
