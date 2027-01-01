# MLflow 3.19.0 base image has no boto3 (docs/measurements.md M0.6).
# Built inside minikube: minikube image build --build-opt=build-arg=MLFLOW_BASE_IMAGE=$MLFLOW_BASE_IMAGE
ARG MLFLOW_BASE_IMAGE
FROM ${MLFLOW_BASE_IMAGE}
RUN pip install --no-cache-dir boto3==1.45.11
