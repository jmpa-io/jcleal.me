
# The deploy container mounts the repo at /go/src/app, so Makefile.common.mk's
# `REPO = $(shell basename $(shell git rev-parse --show-toplevel))` would resolve to 'app' and
# beat the REPO the pipeline passes in, making the SSM lookups below miss. Pin it.
override REPO := jcleal.me

# Default PROJECT, if not given by another Makefile.
ifndef PROJECT
PROJECT=jcleal.me
endif

# The path to the resume metadata file.
RESUME_METADATA ?= resume/metadata.yml

# The path to the resume content.
RESUME_CONTENT ?= resume/data.md

# ---

# The param prefix is the beginning of a path in AWS SSM Parameter Store that
# points to config for this website.
ifeq ($(ENVIRONMENT),prod)
PARAM_PREFIX ?= $(REPO)
else
PARAM_PREFIX ?= $(ENVIRONMENT).$(REPO)
endif

# The hosted zone id in Route53.
HOSTED_ZONE_ID ?= $(shell aws ssm get-parameter --name /$(PARAM_PREFIX)/hosted-zone/id --query 'Parameter.Value' --output text)

# The bucket to upload the website to. The bucket is named after the domain (see cf/website/template.yml).
UPLOAD_BUCKET ?= $(PARAM_PREFIX)

# The arn to the cert stored in ACM.
# NOTE: dev certs (/certs/dev.<site>/arn) live in the dev AWS account, prod certs (/certs/<site>/arn) in prod.
CERT_ARN ?= $(shell aws ssm get-parameter --region us-east-1 --name /certs/$(PARAM_PREFIX)/arn --query 'Parameter.Value' --output text)

pull-config: # Pulls the config pulled from AWS when deploying.
pull-config:
	@echo $(HOSTED_ZONE_ID)
	@echo $(UPLOAD_BUCKET)
	@echo $(CERT_ARN)

# ---

# Services.
# Deployed manually: cert
SERVICE_GROUP_1 = website

# Targets.
cert: ## Deploys the 'cert' stack.
cert: AWS_REGION=us-east-1
cert: ADDITIONAL_PARAMETER_OVERRIDES="HostedZoneId=$(HOSTED_ZONE_ID) "
cert: deploy-cert

# The live prod stack predates the <project>-website-<env> naming, so keep its name and CI updates it in place.
ifeq ($(ENVIRONMENT),prod)
override STACK_NAME := jcleal-me
endif

website: ## Deploys the 'website' stack.
# Prod keeps the zone and certificate it already has (a deploy reuses the previous values of parameters not given).
ifneq ($(ENVIRONMENT),prod)
website: ADDITIONAL_PARAMETER_OVERRIDES+="AcmCertificateArn=$(CERT_ARN) "
website: ADDITIONAL_PARAMETER_OVERRIDES+="HostedZoneId=$(HOSTED_ZONE_ID) "
endif
website: deploy-website

sync: ## Syncs the downloaded website artifact (dist/) to AWS S3; called by the 50-upload pipeline.
sync:
	aws s3 sync --delete dist/ s3://$(UPLOAD_BUCKET)/
ifeq ($(ENVIRONMENT),prod)
	@# The live site sits behind CloudFront; drop its cached copies so visitors get the new content.
	id="$$(aws cloudfront list-distributions --query "DistributionList.Items[?Aliases.Items[?@=='$(PARAM_PREFIX)']].Id | [0]" --output text)"; \
	test -n "$$id" -a "$$id" != None || { echo "no CloudFront distribution has the alias $(PARAM_PREFIX)"; exit 1; }; \
	aws cloudfront create-invalidation --distribution-id "$$id" --paths '/*'
endif

upload: ## Uploads generated website content to AWS S3. Be careful with this command!
upload:
	aws s3 sync --delete dist/public/ s3://$(UPLOAD_BUCKET)/

# ---

generate-website: ## Generates everything related to the 'jcleal.me' website.
generate-website: \
	compile-website \
	generate-resume-pdf \
	generate-workshop-pdfs

compile-website: ## Compiles the 'jcleal.me' website, using hugo.
compile-website: cmd/hugo image-hugo
compile-website: dist/public
	@test -z "$(CI)" || echo "##[group]Compiling website."
	docker run --rm \
		--user $$(id -u):$$(id -g) \
		-w /app \
		-v "$(PWD):/app" \
		-v "$(PWD)/public" \
		-v "$(PWD)/resources" \
		$(REPO)/hugo \
		--logLevel info --destination $<
	@test -z "$(CI)" || echo "##[endgroup]"

generate-resume-pdf: ## Generates 'resume.pdf', using pandoc.
generate-resume-pdf: $(RESUME_METADATA) $(RESUME_CONTENT)
generate-resume-pdf: cmd/pandoc image-pandoc
generate-resume-pdf: dist/public
	@test -z "$(CI)" || echo "##[group]Generating resume.pdf."
	docker run --rm \
	-w /app \
	-v "$(PWD):/app" \
	$(REPO)/pandoc \
		-f markdown \
		-t latex \
		--metadata-file $(RESUME_METADATA) \
		$(RESUME_CONTENT) \
		-o $</resume.pdf
	@test -z "$(CI)" || echo "##[endgroup]"

generate-workshop-pdfs: ## Generates workshop PDFs (bash-101, docker-101), using pandoc/latex.
generate-workshop-pdfs: dist/public
	@test -z "$(CI)" || echo "##[group]Generating bash-101.pdf."
	@mkdir -p dist/public/pdf
	docker run --rm \
	-w /app \
	-v "$(PWD):/app" \
	pandoc/latex:latest \
		-f markdown \
		-t pdf \
		--pdf-engine=xelatex \
		--metadata-file content/bash-101/metadata.yml \
		-M title="Bash 101" \
		content/bash-101/_index.md \
		content/bash-101/part-1.md \
		content/bash-101/part-2.md \
		-o dist/public/pdf/bash-101.pdf
	@test -z "$(CI)" || echo "##[endgroup]"
	@test -z "$(CI)" || echo "##[group]Generating docker-101.pdf."
	docker run --rm \
	-w /app \
	-v "$(PWD):/app" \
	pandoc/latex:latest \
		-f markdown \
		-t pdf \
		--pdf-engine=xelatex \
		--metadata-file content/docker-101/metadata.yml \
		-M title="Docker 101" \
		content/docker-101/_index.md \
		content/docker-101/part-1.md \
		content/docker-101/part-2.md \
		content/docker-101/part-3.md \
		content/docker-101/part-4.md \
		-o dist/public/pdf/docker-101.pdf
	@test -z "$(CI)" || echo "##[endgroup]"

serve: ## Serves this website locally, mounted inside a Docker container.
serve: cmd/hugo image-hugo
serve: dist/public
	@docker run --rm \
		-w /app \
  		-v "$(PWD):/app" \
  		-p "1313:1313" \
		$(REPO)/hugo \
		server --disableFastRender

PHONY += generate-website generate-resume-pdf generate-workshop-pdfs serve

e2e: ## Builds the site for the Playwright suite (base URL + hugo version must match e2e/site.ts) and runs it.
	docker run --rm -v "$(PWD):/src" -w /src hugomods/hugo:exts-0.139.0 hugo --baseURL http://localhost:4171/ --destination dist/e2e --quiet
	cd e2e && npm ci && SITE_DIR=../dist/e2e npx playwright test

PHONY += e2e

screenshots: ## Builds like e2e and writes full-page PNGs to e2e/screenshots/ (asserting the page is really styled).
	docker run --rm -v "$(PWD):/src" -w /src hugomods/hugo:exts-0.139.0 hugo --baseURL http://localhost:4171/ --destination dist/e2e --quiet
	cd e2e && npm ci && SITE_DIR=../dist/e2e npx playwright test render.spec.ts

PHONY += screenshots

e2e-sync: ## Mirrors the shared palette.js + e2e masters (kept here) into the other four repos and verifies them.
	bash e2e/sync-master.sh

PHONY += e2e-sync
---: ## ---

# Includes the common Makefile.
# NOTE: this recursively goes back and finds the `.git` directory and assumes
# this is the root of the project. This could have issues when this assumtion
# is incorrect.
include $(shell d=$$PWD; while [ ! -e "$$d/.git" ] && [ -n "$$d" ]; do d=$${d%/*}; done; echo "$${d:-/}")/Makefile.common.mk

