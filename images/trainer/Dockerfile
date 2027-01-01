# Trainer image for the seed, fine-tune and eval Jobs: torch 2.6.0 cu124 on a CUDA-free base (docs/measurements.md
# M0.3a, M0.4). Built inside minikube by scripts/run-job.sh as $TRAINER_IMAGE_REPO:<hash of this file + lock>:
#   minikube image build --build-opt=build-arg=TRAINER_BASE=$TRAINER_BASE images/trainer
# Job code is not baked in: it is mounted from ConfigMap lifecycle-code at /app.
ARG TRAINER_BASE
FROM ${TRAINER_BASE}
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PIP_DISABLE_PIP_VERSION_CHECK=1
COPY requirements.lock /tmp/requirements.lock
# The lock pins direct dependencies; the resolved set is recorded in the image and logged by the fine-tune Job.
RUN pip install --no-cache-dir -r /tmp/requirements.lock && pip freeze >/opt/trainer-freeze.txt
WORKDIR /app
