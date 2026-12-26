FROM python:3.12-slim
RUN pip install --no-cache-dir cryptography==46.0.3
COPY gate.py /app/
COPY static /app/static
USER 10001
CMD ["python", "/app/gate.py"]
