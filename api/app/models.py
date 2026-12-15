"""Pydantic models: the shape of data going in and out of the API."""

from datetime import datetime

from pydantic import BaseModel, Field, HttpUrl


class MonitorCreate(BaseModel):
    """What a client sends to create a monitor."""

    name: str = Field(min_length=1, max_length=100)
    url: HttpUrl  # rejects anything that isn't a valid http(s) URL


class Monitor(BaseModel):
    """A monitor as the API returns it."""

    id: int
    name: str
    url: str
    created_at: datetime


class Check(BaseModel):
    """One check result (written by the worker from step 6 on)."""

    id: int
    monitor_id: int
    region: str  # where the check ran from: an AWS region, or "local"
    checked_at: datetime
    status_code: int | None  # None when the request failed (timeout, DNS error...)
    response_ms: int | None
    is_up: bool


class RegionStatus(BaseModel):
    """A monitor's latest result from one region."""

    region: str
    is_up: bool
    checked_at: datetime
    response_ms: int | None


class MonitorStatus(BaseModel):
    """One line of the public /status summary."""

    id: int
    name: str
    url: str
    # The latest result from any region:
    is_up: bool | None  # None = not checked yet
    last_checked_at: datetime | None
    response_ms: int | None
    # The latest result from each region that checked it recently, by region name.
    regions: list[RegionStatus] = []
