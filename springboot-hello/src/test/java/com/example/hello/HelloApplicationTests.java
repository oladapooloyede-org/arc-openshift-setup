package com.example.hello;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.web.client.TestRestTemplate;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
class HelloApplicationTests {

    @Autowired
    private TestRestTemplate rest;

    @Test
    void rootSaysHello() {
        assertThat(rest.getForObject("/", String.class)).isEqualTo("Hello, World!");
    }
}
