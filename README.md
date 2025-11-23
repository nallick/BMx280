# BMx280

## Read temperature, barometric pressure, and humidity\* from BME280 and BMP280 sensors on a Linux i2c bus in Swift.

<small>\* Humidity is only available on the BME280.</small>

Portions adapted from [C++ sample code](https://github.com/adafruit/Adafruit_BMP280_Library/blob/master/Adafruit_BMP280.cpp) provided by the nice people at [AdaFruit](https://www.adafruit.com).

### License:
BMx280 is provided under the MIT license. See the LICENSE file for more info.

### Linux preconditions:
Requires the package libi2c-dev, installed by the Linux package manager of your choice.

#### Use:

To add BMx280 to your project, declare a dependency in your Package.swift file,
````
.package(url: "https://github.com/nallick/BMx280.git", from: "1.0.0"),
````
and add one or both dependencies to your target:
````
.target(name: "MyProjectTarget", dependencies: [
        .product(name: "BME280", package: "BMx280"),
        .product(name: "BMP280", package: "BMx280"),
    ]),
````
