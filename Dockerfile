# Web stage: the React app (served at /app) and the @unicloud/ui package (served at /ui/v1), from
# web/. glibc (bookworm), as on the fork: npm installs from this lockfile miss Rollup's native module
# on musl. The Java build below copies the results in; ./mvnw verify itself never needs Node.
FROM node:26-bookworm-slim AS web
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
COPY web/packages/ui/package.json packages/ui/
COPY web/apps/portal/package.json apps/portal/
RUN npm ci --no-audit --no-fund
COPY web/ ./
RUN npm run build && npm run pack:ui && cp packages/ui/dist/unicloud.css dist-ui/unicloud.css

# Build stage: package the app, then build a Java runtime that holds only the modules it uses.
# Alpine (musl) on both stages, because a jlink runtime only runs on the libc it was built for.
FROM eclipse-temurin:25-jdk-alpine AS build
WORKDIR /src
COPY .mvn/ .mvn/
COPY mvnw pom.xml ./
RUN chmod +x mvnw \
 && for pause in 30 60 120 0; do \
      ./mvnw -B -q dependency:go-offline && exit 0; \
      [ "$pause" -gt 0 ] || exit 1; \
      echo "Maven download failed (Maven Central rate limits with 429 when busy); trying again in ${pause}s" >&2; \
      sleep "$pause"; \
    done
# Application Insights Java agent (Task 6): requests, SQL calls and logs as OpenTelemetry traces,
# with no code change. It stays off unless JAVA_TOOL_OPTIONS loads it, which only Azure sets.
ARG AI_AGENT_VERSION=3.7.9
RUN ./mvnw -B -q dependency:copy -Dartifact=com.microsoft.azure:applicationinsights-agent:${AI_AGENT_VERSION} \
        -DoutputDirectory=/agent \
 && mv /agent/applicationinsights-agent-${AI_AGENT_VERSION}.jar /agent/applicationinsights-agent.jar
COPY src/ src/
# The built app and the UI package become static files of the jar (AppHostingController)
COPY --from=web /src/web/apps/portal/dist/ src/main/resources/static/app/
COPY --from=web /src/web/dist-ui/ src/main/resources/static/ui/v1/
RUN ./mvnw -B -q -DskipTests package && cp target/*.jar app.jar

# Split the fat jar into Spring Boot's layers (dependencies change rarely, application on every
# commit), so each deploy pushes and pulls only the small application layer.
RUN java -Djarmode=tools -jar app.jar extract --layers --destination /layers

# Modules found by jdeps, plus ones looked up by name at runtime, which jdeps can't see:
# jdk.charsets (extra charsets for the MySQL connector), jdk.zipfs and jdk.management; and what
# the agent needs: java.instrument (-javaagent), jdk.unsupported and java.net.http.
RUN FOUND="$(jdeps --ignore-missing-deps -q --recursive --multi-release 25 --print-module-deps \
        --class-path '/layers/dependencies/lib/*' /layers/application/app.jar)" \
 && MODULES="$(echo "$FOUND,jdk.charsets,jdk.zipfs,jdk.management,java.instrument,jdk.unsupported,java.net.http" \
        | tr ',' '\n' | sort -u | tr '\n' ',' | sed 's/,$//')" \
 && echo "modules: $MODULES" \
 && jlink --add-modules "$MODULES" \
        --strip-debug --no-man-pages --no-header-files --compress=zip-6 \
        --output /jre

# Run stage: plain Alpine, the trimmed runtime and the app layers
FROM alpine:3.24
ENV JAVA_HOME=/opt/java
ENV PATH="$JAVA_HOME/bin:$PATH"
COPY --from=build /jre $JAVA_HOME
WORKDIR /app
COPY --from=build /layers/dependencies/ ./
COPY --from=build /layers/spring-boot-loader/ ./
COPY --from=build /layers/snapshot-dependencies/ ./
COPY --from=build /layers/application/ ./
COPY --from=build /agent/applicationinsights-agent.jar ./applicationinsights-agent.jar
ARG GIT_SHA=dev
ENV GIT_SHA=$GIT_SHA
EXPOSE 8080
# Numeric uid:gid; Alpine has no user 1000, so without the gid the process would run in group root
USER 1000:1000
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75", "-jar", "app.jar"]