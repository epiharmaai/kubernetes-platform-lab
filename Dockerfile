FROM python:3.12.11-slim-bookworm
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY queueapp.py client.py ./
USER 10001:10001
ENTRYPOINT ["python","queueapp.py"]
CMD ["api"]
