# Built on the Project 2 image so the backend's PySpark, Python and Java
# exactly match the Spark master and worker it submits jobs to.
# Build Project 2 first:  (in the Project 2 folder)  docker compose build
FROM data430-prj2-airflow-spark:latest

WORKDIR /opt/data-api
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app ./app

ENV PORT=8000

# Skip the Airflow entrypoint; dumb-init forwards signals so Ctrl+C and
# "docker compose stop" shut uvicorn down cleanly.
ENTRYPOINT ["/usr/bin/dumb-init", "--"]
# 127.0.0.1 only: the app is reachable solely through its sidecar.
CMD ["sh", "-c", "exec uvicorn app.main:app --host 127.0.0.1 --port ${PORT}"]
