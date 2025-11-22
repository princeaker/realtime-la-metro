from google.transit import gtfs_realtime_pb2
import requests
import logging 
import boto3
import json
import os
import psycopg2
import sys

#rds settings
user_name = os.environ.get("DB_USER")
rds_proxy_host = os.environ.get("DB_PROXY_ENDPOINT")
db_name = os.environ.get("DB_NAME")

logger = logging.getLogger()
logger.setLevel(logging.INFO)

firehose = boto3.client("firehose")
sm = boto3.client("secretsmanager")

def get_db_password(secret_name):
    try:
        get_secret_value_response = sm.get_secret_value(SecretId=secret_name)
        secret = get_secret_value_response['SecretString']
        secret_dict = json.loads(secret)
        return secret_dict['password']
    except Exception as e:
        logger.error("Error retrieving secret from Secrets Manager: %s", e)
        raise

def get_rds_connection():
    logger.info("Retrieving db password from Secrets Manager")
    password = get_db_password("metro_db_secret")
    try:
        logger.info("Connecting to RDS Proxy at %s", rds_proxy_host)
        conn_string = f"host={rds_proxy_host} user={user_name} dbname={db_name} password={password}"
        conn = psycopg2.connect(conn_string)
    except Exception as e:
        logger.error("ERROR: Unexpected error: Could not connect to Postgres instance.")
        logger.error(e)
        raise


def ndjson_blobs(events, max_lines=2000):
    # split large lists into a few manageable chunks
    for i in range(0, len(events), max_lines):
        lines = (json.dumps(e, separators=(',', ':')) for e in events[i:i+max_lines])
        yield ("\n".join(lines) + "\n").encode("utf-8")

def send_to_firehose(stream_name, events):
    for blob in ndjson_blobs(events, max_lines=2000):
        try:
            resp = firehose.put_record(
                DeliveryStreamName=stream_name,
                Record={"Data": blob}
            )
            logger.info("put_record status: %s", resp.get("ResponseMetadata", {}).get("HTTPStatusCode"))
        except Exception as e:
            logger.exception("Failed to put record to firehose: %s", e)
            raise

def get_trip_updates():
    feed = gtfs_realtime_pb2.FeedMessage()
    try:
        update_resp = requests.get('http://gtfs.ltconline.ca/TripUpdate/TripUpdates.pb')
        feed.ParseFromString(update_resp.content)

        if update_resp.status_code != 200:
            logger.error("Failed to fetch data from GTFS endpoint")
            raise Exception
            
    except requests.exceptions.RequestException:
        logger.error("Error fetching data from GTFS endpoints")
        raise
    
    header = {
        "timestamp": feed.header.timestamp,
        "version": feed.header.gtfs_realtime_version
    }


    trip_update_list = []    
    # 3️⃣ Iterate through each trip update entity
    for entity in feed.entity:
        trip_update = entity.trip_update
        trip_id = trip_update.trip.trip_id
        route_id = trip_update.trip.route_id
        vehicle_id = trip_update.vehicle.id if trip_update.HasField("vehicle") else None

        # 4️⃣ For each stop_time_update, build a flat record
        
        for stop in trip_update.stop_time_update:
            record = {
                "feed_type": "trip_update",
                "header": header,
                "trip_id": trip_id,
                "route_id": route_id,
                "vehicle_id": vehicle_id,
                "stop_sequence": stop.stop_sequence,
                "stop_id": stop.stop_id,
                "arrival_time": stop.arrival.time if stop.HasField("arrival") else None,
                "departure_time": stop.departure.time if stop.HasField("departure") else None,
                "delay": stop.arrival.delay if stop.HasField("arrival") else None
            }
            trip_update_list.append(record)

    return trip_update_list

def get_vehicle_positions():
    feed = gtfs_realtime_pb2.FeedMessage()
    try:
        position_resp = requests.get('http://gtfs.ltconline.ca/Vehicle/VehiclePositions.pb')
        feed.ParseFromString(position_resp.content)

        if position_resp.status_code != 200:
            logger.error("Failed to fetch data from GTFS endpoint")
            raise Exception
            
    except requests.exceptions.RequestException:
        logger.error("Error fetching data from GTFS endpoint")
        raise
    
    header = {
        "timestamp": feed.header.timestamp,
        "version": feed.header.gtfs_realtime_version
    }

    vehicle_position_list = []    
    # 3️⃣ Iterate through each vehicle position entity
    for entity in feed.entity:

        record = {
            "feed_type": "vehicle_position",
            "header": header,
            "vehicle_id": entity.id,
            "trip_id": entity.vehicle.trip.trip_id,
            "route_id": entity.vehicle.trip.route_id,
            "start_date": entity.vehicle.trip.start_date,
            "occupancy_status": entity.vehicle.occupancy_status,
            "occupancy_percentage": entity.vehicle.occupancy_percentage,
            "latitude": entity.vehicle.position.latitude,
            "longitude": entity.vehicle.position.longitude,
            "speed": entity.vehicle.position.speed
        }
        vehicle_position_list.append(record)

    return vehicle_position_list


def insert_vehicle_postions_to_db(conn, vehicle_positions):
    vehicle_positions_table_string = """
    Create table if not exists vehicle_positions (vehicle_id VARCHAR(10) PRIMARY KEY,
    trip_id VARCHAR(10),
    route_id VARCHAR(10),
    start_date DATE,
    occupancy_status VARCHAR(20),
    occupancy_percentage INT,
    latitude FLOAT,
    longitude FLOAT,
    speed FLOAT);

    
    """
    with conn.cursor() as cursor:
        cursor.execute(vehicle_positions_table_string)
        for vehicle in vehicle_positions:
            insert_string = """
            INSERT INTO vehicle_positions (vehicle_id, trip_id, route_id, start_date, occupancy_status, occupancy_percentage, latitude, longitude, speed)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT (vehicle_id) DO UPDATE SET
            trip_id = EXCLUDED.trip_id,
            route_id = EXCLUDED.route_id,
            start_date = EXCLUDED.start_date,
            occupancy_status = EXCLUDED.occupancy_status,
            occupancy_percentage = EXCLUDED.occupancy_percentage,
            latitude = EXCLUDED.latitude,
            longitude = EXCLUDED.longitude,
            speed = EXCLUDED.speed;
            """
            cursor.execute(insert_string, (
                vehicle['vehicle_id'],
                vehicle['trip_id'],
                vehicle['route_id'],
                vehicle['start_date'],
                vehicle['occupancy_status'],
                vehicle['occupancy_percentage'],
                vehicle['latitude'],
                vehicle['longitude'],
                vehicle['speed']
            ))
        conn.commit()
        cursor.execute("SELECT * FROM vehicle_positions LIMIT 5;")
        for row in cursor.fetchall():
            logger.info(row)
        cursor.close()
    

def lambda_handler(event, context):
    conn = get_rds_connection()

    trip_update_list = get_trip_updates()
    vehicle_position_list = get_vehicle_positions()
    
    if trip_update_list:
        send_to_firehose("london-metro-data-stream", trip_update_list)
    else:
        logger.info("No trip updates to send to Firehose")

    if vehicle_position_list:
        send_to_firehose("london-metro-data-stream", vehicle_position_list)
        insert_vehicle_postions_to_db(conn, vehicle_position_list)
    else:
        logger.info("No vehicle positions to send to Firehose")

    return {"trip_updates": len(trip_update_list), "vehicle_positions": len(vehicle_position_list)}


