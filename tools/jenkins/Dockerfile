FROM jenkins/jenkins:2.580.3-lts-jdk21

USER root

ARG TERRAFORM_VERSION=1.17.3
ARG KUBECTL_VERSION=1.37.4
ARG HELM_VERSION=3.16.3

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*

# Terraform — статический бинарник (провайдеры берутся из локального зеркала)
RUN curl -fsSL --retry 5 --retry-delay 3 \
      "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" \
      -o /tmp/terraform.zip \
    && unzip -o /tmp/terraform.zip -d /usr/local/bin \
    && chmod 0755 /usr/local/bin/terraform \
    && rm /tmp/terraform.zip \
    && terraform version

# kubectl — для деплоя и smoke-проверок из пайплайна
RUN curl -fsSL --retry 5 --retry-delay 3 \
      "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
      -o /usr/local/bin/kubectl \
    && chmod 0755 /usr/local/bin/kubectl \
    && kubectl version --client

# helm — для helm upgrade --install ... --atomic
RUN curl -fsSL --retry 5 --retry-delay 3 \
      "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz" \
      -o /tmp/helm.tar.gz \
    && tar -xzf /tmp/helm.tar.gz -C /tmp \
    && install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm \
    && rm -rf /tmp/helm.tar.gz /tmp/linux-amd64 \
    && helm version

USER jenkins
