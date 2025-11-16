from google.transit import gtfs_realtime_pb2
import requests
import logging 
import boto3
import json

logger = logging.getLogger()
logger.setLevel(logging.INFO)

firehose = boto3.client("firehose")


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


def lambda_handler(event, context):
    trip_update_list = get_trip_updates()
    vehicle_position_list = get_vehicle_positions()
    
    if trip_update_list:
        send_to_firehose("london-metro-data-stream", trip_update_list)
    else:
        logger.info("No trip updates to send to Firehose")

    if vehicle_position_list:
        send_to_firehose("london-metro-data-stream", vehicle_position_list)
    else:
        logger.info("No vehicle positions to send to Firehose")

    return {"trip_updates": len(trip_update_list), "vehicle_positions": len(vehicle_position_list)}