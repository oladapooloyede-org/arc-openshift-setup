# Build context is assembled by the workflow: this file plus app.jar.
# The UBI OpenJDK runtime image runs /deployments/*.jar automatically and
# works under OpenShift's arbitrary uid.
FROM registry.access.redhat.com/ubi9/openjdk-21-runtime:latest
COPY app.jar /deployments/app.jar
EXPOSE 8080
