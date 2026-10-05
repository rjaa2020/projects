import requests
import json

url = "https://api.retellai.com/v3/list-chats"

payload = {}
headers = {
  'Content-Type': 'application/json',
  'Authorization': 'Bearer key_06fa53101f4551d326da01328f1e'
}

response = requests.request("POST", url, headers=headers, data=payload)

response.raise_for_status()
print(response.json()['items'])