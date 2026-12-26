#pragma once
#include "device.hpp"
#include <ctime>

struct Forecast {
    time_t fetched = 0;
    int temperature = 0, code = 0, low = 0, high = 0;
    std::string date;
};

void weatherInit();
bool weatherDue();
void weatherDelay();
bool weatherReading(Forecast& result, unsigned& ageMinutes);
bool fetchWeather(const WeatherLocation& location);
void weatherLocationChanged();
