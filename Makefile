.PHONY: help update validate pull up down restart ps logs serve-status init sync-golink prune watchdog-install watchdog-uninstall watchdog-status
.DEFAULT_GOAL := help

WAIT_TIMEOUT ?= 300

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

update: ## Pull latest git commits, validate config, pull images, and update the Compose stack
	git pull --ff-only
	$(MAKE) validate
	$(MAKE) init
	$(MAKE) pull
	$(MAKE) up
	$(MAKE) ps

validate: ## Validate Compose configuration and required .env variables
	docker compose config -q

pull: ## Pull latest Docker images
	docker compose pull

up: ## Start or update services and wait until healthy
	docker compose up -d --remove-orphans --wait --wait-timeout $(WAIT_TIMEOUT)
	$(MAKE) sync-golink

down: ## Stop and remove containers
	docker compose down

restart: ## Restart services (pass S=<service> for a single service)
	docker compose restart $(S)

ps: ## Show container status
	docker compose ps

logs: ## Tail logs (pass S=<service> for a single service)
	docker compose logs -f --tail=100 $(S)

serve-status: ## Show Tailscale Serve HTTPS routes
	docker compose exec tailscale tailscale serve status

init: ## Initialize data/ directories and permissions
	./scripts/init-volumes.sh

sync-golink: ## Sync Compose golink labels to http://go/
	./scripts/sync-golink.sh

prune: ## Remove unused Docker images and build cache (preserves volumes)
	docker image prune -af
	docker builder prune -f

watchdog-install: ## Install macOS launchd watchdog for tailscale & adguardhome auto-recovery
	./scripts/watchdog.sh --install

watchdog-uninstall: ## Remove macOS launchd watchdog
	./scripts/watchdog.sh --uninstall

watchdog-status: ## Show launchd watchdog status and recent log
	./scripts/watchdog.sh --status
