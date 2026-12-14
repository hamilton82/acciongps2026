#!/usr/bin/env python3
"""Envía un mensaje de prueba por Firebase Cloud Messaging (HTTP API v1).

La API heredada (server key) está deshabilitada, así que este script usa
una cuenta de servicio de Firebase.

Configuración:
  1. Firebase Console -> Configuracion del proyecto -> Cuentas de servicio
  2. "Generar clave privada" (descarga un archivo JSON)
  3. pip install google-auth requests
  4. python tool/fcm_send.py --credentials mi-clave.json --token TOKEN_DEL_DISPOSITIVO

También puedes enviar a un tema (topic):
  python tool/fcm_send.py --credentials mi-clave.json --topic acciongps

El token del dispositivo lo obtienes en la app (FCM token) o en tu backend
donde la web llama a updateNotificationToken().
"""

import argparse
import json
import sys
from pathlib import Path

import requests
from google.auth.transport.requests import Request
from google.oauth2 import service_account

SCOPES = ["https://www.googleapis.com/auth/firebase.messaging"]
TOKEN_URL = "https://oauth2.googleapis.com/token"
FCM_URL = "https://fcm.googleapis.com/v1/projects/{project_id}/messages:send"


def parse_args():
    parser = argparse.ArgumentParser(description="Enviar mensaje de prueba por FCM v1")
    parser.add_argument("--credentials", required=True, help="Ruta al JSON de la cuenta de servicio")
    parser.add_argument("--token", help="Token FCM de un dispositivo (FCM_TOKEN)")
    parser.add_argument("--topic", help="Tema de FCM (sin el prefijo /topics/)")
    parser.add_argument("--title", default="Accion GPS", help="Titulo de la notificacion")
    parser.add_argument("--body", default="Mensaje de prueba desde FCM v1", help="Cuerpo de la notificacion")
    parser.add_argument("--data", action="append", default=[], metavar="clave=valor",
                        help="Par de datos data-only, repetible (ej: --data eventId=123)")
    return parser.parse_args()


def main():
    args = parse_args()
    if not args.token and not args.topic:
        sys.exit("Error: indica --token o --topic")

    creds_path = Path(args.credentials)
    if not creds_path.exists():
        sys.exit(f"Error: no existe el archivo de credenciales: {creds_path}")

    try:
        account_info = json.loads(creds_path.read_text(encoding="utf-8"))
        project_id = account_info["project_id"]
        creds = service_account.Credentials.from_service_account_file(str(creds_path), scopes=SCOPES)
    except Exception as exc:  # noqa: BLE001
        sys.exit(f"Error leyendo credenciales: {exc}")

    if not creds.valid:
        creds.refresh(Request())
    access_token = creds.token

    data_payload = {}
    for item in args.data:
        if "=" not in item:
            sys.exit(f"Error en --data '{item}': formato clave=valor")
        key, value = item.split("=", 1)
        data_payload[key] = value

    message = {
        "notification": {"title": args.title, "body": args.body},
        "android": {"priority": "high", "notification": {"channel_id": "high_importance_channel"}},
    }
    if data_payload:
        message["data"] = data_payload
    if args.token:
        message["token"] = args.token
    else:
        message["topic"] = args.topic

    response = requests.post(
        FCM_URL.format(project_id=project_id),
        headers={
            "Authorization": f"Bearer {access_token}",
            "Content-Type": "application/json; UTF-8",
        },
        json={"message": message},
        timeout=30,
    )

    if response.status_code == 200:
        print(f"OK - mensaje enviado. name={response.json().get('name')}")
        print(f"Proyecto: {project_id}")
        print(f"Destino: {args.token or ('topic ' + args.topic)}")
    else:
        print(f"ERROR HTTP {response.status_code}")
        print(response.text)
        sys.exit(1)


if __name__ == "__main__":
    main()
